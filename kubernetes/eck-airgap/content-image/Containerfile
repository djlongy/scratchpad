# Air-gap content for the Elastic stack: Kibana product docs, Security Labs and ML
# models, served by an unprivileged nginx. Everything is downloaded and checked at
# build time; the running container fetches nothing, so new content means a new
# build and a new tag.
#
# One base image for both stages: it already ships curl and busybox (md5sum,
# sha256sum, awk), so the build needs no package mirror and only one image to mirror
# into an air gap. The fetch stage reaches the internet through HTTP_PROXY,
# HTTPS_PROXY and NO_PROXY when the build environment sets them (buildah and podman
# pass them into RUN steps without recording them in the image).
#
#   podman build --build-arg KIBANA_MINOR=9.5 -t elastic-content:9.5-local .

# nginxinc/nginx-unprivileged:1.29.8-alpine. A site with a registry mirror passes the
# mirrored copy of the same digest as BASE_IMAGE.
ARG BASE_IMAGE=docker.io/nginxinc/nginx-unprivileged@sha256:0c79d56aee561a1d81c63f00eee5fb5fe29279560cdc55e91425133104c7fbe6

FROM ${BASE_IMAGE} AS fetch
# Must match the Kibana minor version the stack runs: Kibana only installs the
# product docs built for its own minor.
ARG KIBANA_MINOR=9.5
# Both ELSER builds: the default inference endpoint .elser-2-elasticsearch uses the
# generic elser_model_2; the x86 build is the faster one for a deployment you create.
ARG MODELS="elser_model_2 elser_model_2_linux-x86_64"
COPY fetch.sh /tmp/fetch.sh
RUN KIBANA_MINOR="$KIBANA_MINOR" MODELS="$MODELS" OUT=/tmp/out sh /tmp/fetch.sh

FROM ${BASE_IMAGE}
ARG KIBANA_MINOR=9.5
LABEL org.opencontainers.image.title="elastic-content" \
      org.opencontainers.image.description="Kibana ${KIBANA_MINOR} product docs, Security Labs and ELSER models for an air-gapped Elastic stack"
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=fetch /tmp/out/ /usr/share/nginx/html/
USER 101
EXPOSE 8080
