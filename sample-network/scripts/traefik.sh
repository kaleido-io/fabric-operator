#!/bin/bash
#
# Copyright contributors to the Hyperledger Fabric Operator project
#
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at:
#
# 	  http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

# ----------------------------------------------------------------------------
# Traefik TLS-passthrough routing for a subset of Fabric nodes.
#
# When TRAEFIK_INGRESS=true, the listed TRAEFIK_NODES are exposed through the
# Traefik controller (on TRAEFIK_HTTPS_PORT, default 8443) instead of the
# ingress-nginx controller (on :443). Every other node keeps its ingress-nginx
# Ingress on :443. One network therefore exercises BOTH controllers.
#
# Traefik cannot do TLS passthrough via a plain Kubernetes Ingress, so each
# routed node gets a Traefik IngressRouteTCP custom resource with
# tls.passthrough=true and a HostSNI(...) match on the node's ingress hostname,
# forwarding the raw TLS stream straight to the node's gRPC service port.
#
# TRAEFIK_NODES is a space-separated list of `type:name` entries, where type is
# `peer` or `orderer` and name is the component (instance) name, e.g.
#   TRAEFIK_NODES="peer:org2-peer1 orderer:org0-orderersnode1"
# ----------------------------------------------------------------------------

# Ingress hostname a client uses (and the TLS SNI) for a Traefik-routed node.
function traefik_node_host() {
  local type=$1
  local name=$2
  case "$type" in
    peer)    echo "${NS}-${name}-peer.${INGRESS_DOMAIN}" ;;
    orderer) echo "${NS}-${name}-orderer.${INGRESS_DOMAIN}" ;;
    *) echo "::unknown-type::${type}" ; return 1 ;;
  esac
}

# Backing Kubernetes Service name (the operator names the node service after the
# component instance) and its gRPC (TLS) service port.
function traefik_node_service() { echo "$2"; }
function traefik_node_port() {
  local type=$1
  case "$type" in
    peer)    echo 7051 ;;   # peer-api
    orderer) echo 7050 ;;   # orderer-grpc
    *) return 1 ;;
  esac
}

# Emit the ingress hostnames of all Traefik-routed nodes (one per line). Used by
# the CoreDNS override so in-cluster clients resolve these hosts to the Traefik
# controller rather than the ingress-nginx controller.
function traefik_node_hosts() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0
  local entry type name
  for entry in ${TRAEFIK_NODES}; do
    type="${entry%%:*}"
    name="${entry##*:}"
    traefik_node_host "$type" "$name"
  done
}

# Return 0 if the given node (type name) is routed through Traefik.
function traefik_routes_node() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 1
  local type=$1 name=$2 entry
  for entry in ${TRAEFIK_NODES}; do
    [ "${entry}" = "${type}:${name}" ] && return 0
  done
  return 1
}

# Ingress port a client should use for a node: the Traefik port when the node is
# routed through Traefik, otherwise the standard ingress-nginx :443.
function node_ingress_port() {
  if traefik_routes_node "$1" "$2"; then
    echo "${TRAEFIK_HTTPS_PORT}"
  else
    echo 443
  fi
}

function apply_traefik_routes() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0

  push_fn "Applying Traefik IngressRouteTCP passthrough routes"

  local entry type name host svc port
  for entry in ${TRAEFIK_NODES}; do
    type="${entry%%:*}"
    name="${entry##*:}"
    host="$(traefik_node_host "$type" "$name")"
    svc="$(traefik_node_service "$type" "$name")"
    port="$(traefik_node_port "$type")"

    log "  ${type} ${name}: HostSNI(${host}) -> ${svc}:${port} (passthrough)"

    cat <<EOF | kubectl -n $NS apply -f -
---
apiVersion: traefik.io/v1alpha1
kind: IngressRouteTCP
metadata:
  name: ${name}-passthrough
  labels:
    app.kubernetes.io/managed-by: fabric-sample-network
spec:
  entryPoints:
    - websecure
  routes:
    - match: HostSNI(\`${host}\`)
      services:
        - name: ${svc}
          port: ${port}
  tls:
    passthrough: true
EOF
  done

  pop_fn
}

function delete_traefik_routes() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0

  push_fn "Deleting Traefik IngressRouteTCP routes"

  kubectl -n $NS delete ingressroutetcp \
    -l app.kubernetes.io/managed-by=fabric-sample-network \
    --ignore-not-found=true >> ${LOG_FILE} 2>&1 || true

  pop_fn
}
