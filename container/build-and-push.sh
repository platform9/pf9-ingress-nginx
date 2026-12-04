#!/usr/bin/env bash
# Build an image of platform9/pf9-ingress-nginx (our fork of chainguard-forks/ingress-nginx) and push it to
# quay.io/platform9. Run by hand in TeamCity: make -C container push. Works the same on a dev machine.
# This script comes from the checked out branch (main, or a private branch). What gets built depends on IMAGE_VERSION:
#   IMAGE_VERSION=v1.15.17  builds the source of the release tag controller-v1.15.17,
#                           image tag v1.15.17-<BUILD_NUMBER>
#   IMAGE_VERSION empty     builds the checked out branch itself, image tag <branch>-<BUILD_NUMBER>,
#                           for example main-57 or private-aubale-PCD-1-57
# Inputs (env): BUILD_NUMBER (set by TeamCity), IMAGE_VERSION (optional),
# DRY_RUN (1 or true = build and check, do not push; empty, 0 or false = push).
# No docker login here: the agents are already logged in to quay.io, like for the other container jobs.
set -euo pipefail

FORK_URL="https://github.com/platform9/pf9-ingress-nginx.git"
IMAGE_REPO="quay.io/platform9/ingress-nginx-controller"
BUILD_REGISTRY="pf9-build/ingress-nginx"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAG_SRC="${SRC}/ingress-nginx-src"
LOG_DIR="${SRC}/ingress-nginx-logs"
BUILD_SRC="${SRC}"
BASE_IMAGE=""
IMAGE_VERSION="${IMAGE_VERSION:-}"
BUILD_NUMBER="${BUILD_NUMBER:?BUILD_NUMBER is required (TeamCity sets it)}"
DRY_RUN="${DRY_RUN:-}"
GIT_TAG=""
VERSION=""
BUILT_IMAGE=""
FINAL_IMAGE=""

log() {
	echo "$(date -u '+%F %T') $*"
}

# The branch that is checked out: TeamCity's logical branch name, else git's.
current_branch() {
	local branch="${TEAMCITY_BUILD_BRANCH:-}"
	if [[ -z "${branch}" || "${branch}" == "<default>" ]]; then
		branch="$(git -C "${SRC}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
	fi
	echo "${branch:-unknown}"
}

# v1.15.17 or controller-v1.15.17 selects the release tag. Empty builds the checked out branch, and the
# image tag names that branch (private/aubale/x -> private-aubale-x), so a branch never looks like main.
resolve_version() {
	local label branch
	branch="$(current_branch)"
	label="${branch//[^A-Za-z0-9_.-]/-}"
	label="${label:0:60}"
	if [[ -n "${IMAGE_VERSION}" ]]; then
		label="${IMAGE_VERSION#controller-}"
		if [[ ! "${label}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
			log "ERROR: IMAGE_VERSION '${IMAGE_VERSION}' must look like v1.15.17, or be empty to build main"
			exit 1
		fi
		GIT_TAG="controller-${label}"
	fi
	VERSION="${label}-${BUILD_NUMBER}"
	BUILT_IMAGE="${BUILD_REGISTRY}/controller:${VERSION}"
	FINAL_IMAGE="${IMAGE_REPO}:${VERSION}"
}

check_inputs() {
	local tool
	for tool in docker git make; do
		command -v "${tool}" >/dev/null || {
			log "ERROR: ${tool} not found on this agent"
			exit 1
		}
	done
	docker buildx version >/dev/null || {
		log "ERROR: docker buildx is not available on this agent"
		exit 1
	}
	resolve_version
	# A typo like DRY_RUN=ture must not silently skip the push.
	case "${DRY_RUN}" in
	"" | 0 | false) DRY_RUN="" ;;
	1 | true) DRY_RUN="yes" ;;
	*)
		log "ERROR: DRY_RUN must be empty, 0, false, 1 or true, got '${DRY_RUN}'"
		exit 1
		;;
	esac
	if [[ ! -f "${SRC}/images/nginx/TAG" || ! -f "${SRC}/Makefile" ]]; then
		log "ERROR: ${SRC} is not a checkout of the ingress-nginx fork"
		exit 1
	fi
}

# Release tags point at Chainguard's commits, which do not have this script, so the tag is cloned
# next to the main checkout instead of being checked out in its place.
prepare_source() {
	if [[ -z "${GIT_TAG}" ]]; then
		return 0
	fi
	if [[ -z "$(git ls-remote --tags "${FORK_URL}" "refs/tags/${GIT_TAG}")" ]]; then
		log "ERROR: tag ${GIT_TAG} does not exist in ${FORK_URL}"
		exit 1
	fi
	log "cloning tag ${GIT_TAG}"
	rm -rf "${TAG_SRC}"
	git -c advice.detachedHead=false clone --quiet --depth 1 --branch "${GIT_TAG}" "${FORK_URL}" "${TAG_SRC}"
	BUILD_SRC="${TAG_SRC}"
}

# Runs a command with all output in a log file. On failure the last lines go to the build log.
run_logged() {
	local logfile="$1"
	shift
	if ! "$@" >"${logfile}" 2>&1; then
		log "ERROR: '$*' failed, last lines of ${logfile}:"
		tail -n 40 "${logfile}"
		return 1
	fi
}

# The fork's build runs as root in a container and leaves root-owned, read-only go caches in the
# source it builds. TeamCity (agent user) cannot clean those, so they are removed, and the ownership
# of the rest is handed back, from a container. The locally built nginx base image is used (it is
# alpine), so no extra image has to be pulled.
fix_ownership() {
	if [[ -z "${BASE_IMAGE}" ]] || ! docker image inspect "${BASE_IMAGE}" >/dev/null 2>&1; then
		return 0 # the base image was never built, so nothing root-owned exists yet
	fi
	docker run --rm --user 0 -v "${SRC}:/work" --entrypoint /bin/sh "${BASE_IMAGE}" \
		-c "rm -rf /work/.modcache /work/ingress-nginx-src && chown -R $(id -u):$(id -g) /work && chmod -R u+w /work" >/dev/null || {
		log "ERROR: could not hand the checkout back to the agent user, the next clean checkout will fail"
		return 1
	}
}

cleanup() {
	local status=0
	# Before the base image is removed, the cleanup container is started from it.
	fix_ownership || status=1
	rm -rf "${TAG_SRC}" || status=1
	docker rmi -f "${BUILT_IMAGE}" "${FINAL_IMAGE}" >/dev/null 2>&1 || true
	if [[ -n "${BASE_IMAGE}" ]]; then
		docker rmi -f "${BASE_IMAGE}" >/dev/null 2>&1 || true
	fi
	if ((status != 0)); then
		exit 1
	fi
}

check_release() {
	local output release
	output="$(docker run --rm --entrypoint /nginx-ingress-controller "${BUILT_IMAGE}" --version)"
	release="$(grep -F 'Release:' <<<"${output}" || true)"
	release="${release//[[:space:]]/}"
	if [[ "${release}" != "Release:${VERSION}" ]]; then
		log "ERROR: expected 'Release: ${VERSION}' from --version, got:"
		echo "${output}"
		return 1
	fi
}

main() {
	check_inputs
	trap cleanup EXIT
	mkdir -p "${LOG_DIR}"
	prepare_source
	log "building ${VERSION} from $(git -C "${BUILD_SRC}" describe --tags --always --match 'controller-v*' 2>/dev/null || true) (commit $(git -C "${BUILD_SRC}" rev-parse --short HEAD))"

	# The build number keeps two builds on one agent from removing each other's base image.
	BASE_IMAGE="${BUILD_REGISTRY}-nginx:$(cat "${BUILD_SRC}/images/nginx/TAG")-${BUILD_NUMBER}"
	log "building nginx base ${BASE_IMAGE} (log: nginx-base.log)"
	run_logged "${LOG_DIR}/nginx-base.log" \
		docker buildx build --platform=linux/amd64 --load -t "${BASE_IMAGE}" "${BUILD_SRC}/images/nginx/rootfs"

	# A release tag has its own GOLANG_VERSION, which is old. The Go version of the checked out branch wins.
	log "building controller ${VERSION} with Go $(<"${SRC}/GOLANG_VERSION") (log: controller.log)"
	run_logged "${LOG_DIR}/controller.log" \
		make -C "${BUILD_SRC}" BASE_IMAGE="${BASE_IMAGE}" ARCH=amd64 TAG="${VERSION}" REGISTRY="${BUILD_REGISTRY}" \
		GO_VERSION="$(<"${SRC}/GOLANG_VERSION")" clean-image build image

	log "checking the image"
	check_release
	docker run --rm --entrypoint nginx "${BUILT_IMAGE}" -v

	if [[ -n "${DRY_RUN}" ]]; then
		log "DRY_RUN set, not pushing ${FINAL_IMAGE}"
		return
	fi
	docker tag "${BUILT_IMAGE}" "${FINAL_IMAGE}"
	docker push "${FINAL_IMAGE}"
	log "published ${FINAL_IMAGE}"
	# Same files, same format (no trailing newline) as the other container jobs: the chart jobs read them.
	mkdir -p "${SRC}/build"
	printf '%s' "${VERSION}" >"${SRC}/build/container-tag"
	printf '%s' "${FINAL_IMAGE}" >"${SRC}/build/container-full-tag"
	echo "##teamcity[buildStatus text='published ${FINAL_IMAGE}']"
}

main "$@"
