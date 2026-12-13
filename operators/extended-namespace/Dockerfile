# Copyright 2026 The TLM Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Build context is the repository root:
#   docker build -f operators/extended-namespace/Dockerfile .
# Both base images are pinned by digest (golang 1.26.7, distroless static-debian12 nonroot).
# No --platform or GOARCH: the legacy docker builder (no buildx) sets neither, and both base
# images resolve to the host architecture (arm64 on this machine), so the binary matches it.

FROM golang:1.26.7@sha256:e30143be198ab04cf7ba25fba83ab3a692ca584c994aad0bf131fa0eb32dd8c1 AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY api/ api/
COPY operators/extended-namespace/ operators/extended-namespace/
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -o /manager ./operators/extended-namespace

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY --from=builder /manager /manager
USER 65532:65532
ENTRYPOINT ["/manager"]
