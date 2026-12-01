#!/usr/bin/env bash
# Build this checkout of platform9/pf9-ingress-nginx (our fork of chainguard-forks/ingress-nginx) and push it
# to quay.io/platform9. Run by hand in TeamCity: make -C container push. Works the same on a dev machine.
# Image tag: <IMAGE_VERSION>-<TeamCity build number>, for example v1.15.17-57.
# Inputs (env): IMAGE_VERSION (e.g. v1.15.17), PF9_BUILD_NUMBER, DRY_RUN (any value = build, do not push).
# The fork's TAG file and chart appVersion are stale, so the version has to be given.
# No docker login here: the agents are already logged in to quay.io, like for the other container jobs.
set -euo pipefail

IMAGE_REPO="quay.io/platform9/ingress-nginx-controller"
BUILD_REGISTRY="pf9-build/ingress-nginx"
CLEANUP_IMAGE="alpine:3"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="${SRC}/ingress-nginx-logs"
BASE_IMAGE=""
IMAGE_VERSION="${IMAGE_VERSION:?IMAGE_VERSION is required, for example v1.15.17}"
PF9_BUILD_NUMBER="${PF9_BUILD_NUMBER:?PF9_BUILD_NUMBER is required}"
DRY_RUN="${DRY_RUN:-}"
VERSION="${IMAGE_VERSION}-${PF9_BUILD_NUMBER}"
BUILT_IMAGE="${BUILD_REGISTRY}/controller:${VERSION}"
FINAL_IMAGE="${IMAGE_REPO}:${VERSION}"

log() {
	echo "$(date -u '+%F %T') $*"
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
	if [[ ! "${IMAGE_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		log "ERROR: IMAGE_VERSION '${IMAGE_VERSION}' must look like v1.15.17"
		exit 1
	fi
	if [[ ! -f "${SRC}/images/nginx/TAG" || ! -f "${SRC}/Makefile" ]]; then
		log "ERROR: ${SRC} is not a checkout of the ingress-nginx fork"
		exit 1
	fi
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
# checkout. TeamCity (agent user) cannot clean those, so ownership is handed back from a container.
fix_ownership() {
	docker run --rm -v "${SRC}:/work" --entrypoint /bin/sh "${CLEANUP_IMAGE}" \
		-c "rm -rf /work/.modcache && chown -R $(id -u):$(id -g) /work && chmod -R u+w /work" >/dev/null ||
		log "WARN: could not fix ownership of ${SRC}, the next clean checkout may fail"
}

cleanup() {
	docker rmi -f "${BUILT_IMAGE}" "${FINAL_IMAGE}" >/dev/null 2>&1 || true
	if [[ -n "${BASE_IMAGE}" ]]; then
		docker rmi -f "${BASE_IMAGE}" >/dev/null 2>&1 || true
	fi
	fix_ownership
}

main() {
	check_inputs
	trap cleanup EXIT
	mkdir -p "${LOG_DIR}"
	log "building ${VERSION} from commit $(git -C "${SRC}" rev-parse --short HEAD)"

	BASE_IMAGE="${BUILD_REGISTRY}-nginx:$(cat "${SRC}/images/nginx/TAG")"
	log "building nginx base ${BASE_IMAGE} (log: nginx-base.log)"
	run_logged "${LOG_DIR}/nginx-base.log" \
		docker buildx build --platform=linux/amd64 --load -t "${BASE_IMAGE}" "${SRC}/images/nginx/rootfs"

	log "building controller ${VERSION} (log: controller.log)"
	run_logged "${LOG_DIR}/controller.log" \
		make -C "${SRC}" BASE_IMAGE="${BASE_IMAGE}" ARCH=amd64 TAG="${VERSION}" REGISTRY="${BUILD_REGISTRY}" \
		clean-image build image

	log "checking the image"
	docker run --rm --entrypoint /nginx-ingress-controller "${BUILT_IMAGE}" --version |
		grep -E "Release:[[:space:]]+${VERSION}\$"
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
