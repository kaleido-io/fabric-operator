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

# cluster "group" commands.  Like "main" for the fabric-cli "cluster" sub-command
function cluster_command_group() {

  # Default COMMAND is 'init' if not specified
  if [ "$#" -eq 0 ]; then
    COMMAND="init"

  else
    COMMAND=$1
    shift
  fi

  if [ "${COMMAND}" == "init" ]; then
    log "Initializing K8s cluster"
    cluster_init
    log "🏁 - Cluster is ready"

  elif [ "${COMMAND}" == "clean" ]; then
    log "Cleaning k8s cluster"
    cluster_clean
    log "🏁 - Cluster is cleaned"

  elif [ "${COMMAND}" == "load-images" ]; then
    log "Loading Docker images"
    pull_docker_images

    if [ "${CLUSTER_RUNTIME}" == "kind" ]; then
      kind_load_images
    fi

    log "🏁 - Images are ready"

  else
    print_help
    exit 1
  fi
}

function pull_docker_images() {
  push_fn "Pulling docker images for Fabric ${FABRIC_VERSION}"

  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_OPERATOR_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_CONSOLE_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_DEPLOYER_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_CA_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_PEER_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $FABRIC_ORDERER_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $INIT_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $COUCHDB_IMAGE
  $CONTAINER_CLI pull ${CONTAINER_NAMESPACE} $GRPCWEB_IMAGE

  pop_fn
}

function kind_load_images() {
  push_fn "Loading docker images to KIND control plane"

  kind load docker-image $FABRIC_OPERATOR_IMAGE
  kind load docker-image $FABRIC_CONSOLE_IMAGE
  kind load docker-image $FABRIC_DEPLOYER_IMAGE
  kind load docker-image $FABRIC_CA_IMAGE
  kind load docker-image $FABRIC_PEER_IMAGE
  kind load docker-image $FABRIC_ORDERER_IMAGE
  kind load docker-image $INIT_IMAGE
  kind load docker-image $COUCHDB_IMAGE
  kind load docker-image $GRPCWEB_IMAGE

  pop_fn
}

function cluster_init() {
  apply_fabric_crds
  apply_nginx_ingress

  wait_for_nginx_ingress

  # Optional second controller (no-op unless TRAEFIK_INGRESS=true). Applied
  # before the CoreDNS override so its ClusterIP is available for the split.
  apply_traefik_ingress
  wait_for_traefik_ingress

  if [ "${COREDNS_DOMAIN_OVERRIDE}" == true ]; then
    apply_coredns_domain_override
  fi

  if [ "${STAGE_DOCKER_IMAGES}" == true ]; then
    pull_docker_images
    kind_load_images
  fi
}

function apply_fabric_crds() {
  push_fn "Applying Fabric CRDs"

  $KUSTOMIZE_BUILD ../config/crd | kubectl apply -f -

  pop_fn
}

function delete_fabric_crds() {
  push_fn "Deleting Fabric CRDs"

  $KUSTOMIZE_BUILD ../config/crd | kubectl delete -f -

  pop_fn
}

function apply_nginx_ingress() {
  push_fn "Applying ingress controller"

  $KUSTOMIZE_BUILD ../config/ingress/${CLUSTER_RUNTIME} | kubectl apply -f -

  sleep 5

  pop_fn
}

function delete_nginx_ingress() {
  push_fn "Deleting ${CLUSTER_RUNTIME} ingress controller"

  $KUSTOMIZE_BUILD ../config/ingress/${CLUSTER_RUNTIME} | kubectl delete -f -

  pop_fn
}

function wait_for_nginx_ingress() {
  push_fn "Waiting for ingress controller"

  # Give the ingress controller a chance to get set up in the namespace
  sleep 5

  kubectl wait --namespace ingress-nginx \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller \
    --timeout=2m

  pop_fn
}

# --- Traefik ingress controller (optional, alongside ingress-nginx) ----------
# No-ops unless TRAEFIK_INGRESS=true. Only a kind variant is provided; k3s users
# must add config/ingress/traefik/k3s.
function apply_traefik_ingress() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0

  push_fn "Applying Traefik ingress controller"

  $KUSTOMIZE_BUILD ../config/ingress/traefik/${CLUSTER_RUNTIME} | kubectl apply -f -

  sleep 5

  pop_fn
}

function delete_traefik_ingress() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0

  push_fn "Deleting Traefik ingress controller"

  $KUSTOMIZE_BUILD ../config/ingress/traefik/${CLUSTER_RUNTIME} | kubectl delete --ignore-not-found=true -f -

  pop_fn
}

function wait_for_traefik_ingress() {
  [ "${TRAEFIK_INGRESS}" = true ] || return 0

  push_fn "Waiting for Traefik ingress controller"

  sleep 5

  kubectl wait --namespace traefik \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/name=traefik \
    --timeout=2m

  pop_fn
}

# Allow pods running in kubernetes to access services at the ingress domain *.localho.st.
#
# This function identifies the CLUSTER-IP for the ingress controller and overrides the coredns
# with a wildcard domain match to the IP.  Clients using public DNS will always resolve
# *.localho.st as 127.0.0.1, routing to the ingress on the host loopback interface.  Clients
# resolving *.localho.st on the kube DNS (e.g., pods running in the cluster) will resolve the
# dummy DNS wildcard entry, routing to the kube internal IP address for the ingress controller.
function apply_coredns_domain_override() {

  CLUSTER_IP=$(kubectl -n ingress-nginx get svc ingress-nginx-controller -o json | jq -r .spec.clusterIP)

  # When Traefik is enabled, resolve the Traefik-routed node hostnames to the
  # Traefik controller's ClusterIP (so in-cluster clients — e.g. cross-org gossip
  # to a routed peer's advertised external endpoint — reach Traefik), while every
  # other *.localho.st name keeps routing to ingress-nginx. The per-host `rewrite
  # stop` rules are evaluated before the wildcard rewrite and halt on a match, so
  # a routed host never falls through to the nginx wildcard.
  TRAEFIK_REWRITES=""
  TRAEFIK_HOSTS_ENTRY=""
  if [ "${TRAEFIK_INGRESS}" = true ]; then
    TRAEFIK_IP=$(kubectl -n traefik get svc traefik -o json | jq -r .spec.clusterIP)
    local h
    for h in $(traefik_node_hosts); do
      TRAEFIK_REWRITES="${TRAEFIK_REWRITES}        rewrite stop name exact ${h} host.traefik.internal
"
    done
    TRAEFIK_HOSTS_ENTRY="          ${TRAEFIK_IP} host.traefik.internal
"
    log "CoreDNS: routing $(echo $(traefik_node_hosts)) to Traefik CLUSTER-IP $TRAEFIK_IP"
  fi

  push_fn "Applying CoreDNS overrides for ingress domain $INGRESS_DOMAIN at CLUSTER-IP $CLUSTER_IP"

  cat <<EOF | kubectl apply -f -
---
kind: ConfigMap
apiVersion: v1
metadata:
  name: coredns
  namespace: kube-system
data:
  Corefile: |
    .:53 {
        errors
        health {
           lameduck 5s
        }
        ready
${TRAEFIK_REWRITES}        rewrite name regex (.*)\.localho\.st host.ingress.internal
        hosts {
${TRAEFIK_HOSTS_ENTRY}          ${CLUSTER_IP} host.ingress.internal
          fallthrough
        }
        kubernetes cluster.local in-addr.arpa ip6.arpa {
           pods insecure
           fallthrough in-addr.arpa ip6.arpa
           ttl 30
        }
        prometheus :9153
        forward . /etc/resolv.conf {
           max_concurrent 1000
        }
        cache 30
        loop
        reload
        loadbalance
    }
EOF

  kubectl -n kube-system rollout restart deployment/coredns

  pop_fn
}

function cluster_clean() {
  delete_fabric_crds
  delete_nginx_ingress
  delete_traefik_ingress
}






