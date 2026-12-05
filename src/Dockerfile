# Custom daprd (Dapr v1.18.4) with JetStream create-if-absent overlays.
# State: creates missing KV buckets (replicas/storage metadata on create only).
# PubSub: creates missing streams (streamName + streamSubjects) and durable consumers.

ARG GO_VERSION=1.26.5
ARG DAPR_VERSION=v1.18.4
ARG COMPONENTS_CONTRIB_VERSION=v1.18.4

FROM golang:${GO_VERSION}-bookworm AS build
ARG DAPR_VERSION
ARG COMPONENTS_CONTRIB_VERSION
ENV GOTOOLCHAIN=auto

RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates make \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --depth 1 --branch "${COMPONENTS_CONTRIB_VERSION}" https://github.com/dapr/components-contrib.git
RUN git clone --depth 1 --branch "${DAPR_VERSION}" https://github.com/dapr/dapr.git

COPY overlays/state-jetstream/jetstream.go /src/components-contrib/state/jetstream/jetstream.go
COPY overlays/pubsub-jetstream/jetstream.go /src/components-contrib/pubsub/jetstream/jetstream.go
COPY overlays/pubsub-jetstream/metadata.go /src/components-contrib/pubsub/jetstream/metadata.go

WORKDIR /src/dapr
RUN go mod edit -replace github.com/dapr/components-contrib=/src/components-contrib \
  && go mod tidy \
  && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags=allcomponents -ldflags="-s -w" -o /out/daprd ./cmd/daprd

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/daprd /daprd
EXPOSE 3500 50001
ENTRYPOINT ["/daprd"]
