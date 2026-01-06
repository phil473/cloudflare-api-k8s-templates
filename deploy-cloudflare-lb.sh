#!/bin/bash
# =============================================================================
# Cloudflare Load Balancer + Tunnels Deployment Script
# =============================================================================
# This script creates:
# - 3 Cloudflare Tunnels (one per environment: dev, staging, prod)
# - Health monitors for each environment
# - Origin pools pointing to the tunnels
# - A load balancer with URL-based routing
#
# API Documentation Sources (from Cloudflare MCP):
# - Tunnel API: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/
# - Monitor API: https://developers.cloudflare.com/load-balancing/monitors/create-monitor/
# - Pool API: https://developers.cloudflare.com/api/resources/load_balancers/subresources/pools/methods/create/
# - Load Balancer API: https://developers.cloudflare.com/load-balancing/load-balancers/create-load-balancer/
# =============================================================================

set -euo pipefail

# =============================================================================
# Configuration - UPDATE THESE VALUES
# =============================================================================
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"
CLOUDFLARE_ZONE_ID="${CLOUDFLARE_ZONE_ID:-}"
DOMAIN="${DOMAIN:-example.com}"

# Environment configuration
ENVIRONMENTS=("dev" "staging" "prod")
declare -A ENV_HOSTNAMES=(
    ["dev"]="dev.${DOMAIN}"
    ["staging"]="staging.${DOMAIN}"
    ["prod"]="app.${DOMAIN}"
)
declare -A ENV_SERVICES=(
    ["dev"]="http://app-service.dev.svc.cluster.local:80"
    ["staging"]="http://app-service.staging.svc.cluster.local:80"
    ["prod"]="http://app-service.prod.svc.cluster.local:80"
)
HEALTH_CHECK_PATH="/health"

# Output directory for generated files
OUTPUT_DIR="./generated"
mkdir -p "${OUTPUT_DIR}"

# =============================================================================
# Helper Functions
# =============================================================================

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
    exit 1
}

check_prerequisites() {
    if [[ -z "${CLOUDFLARE_API_TOKEN}" ]]; then
        error "CLOUDFLARE_API_TOKEN environment variable is required"
    fi
    if [[ -z "${CLOUDFLARE_ACCOUNT_ID}" ]]; then
        error "CLOUDFLARE_ACCOUNT_ID environment variable is required"
    fi
    if [[ -z "${CLOUDFLARE_ZONE_ID}" ]]; then
        error "CLOUDFLARE_ZONE_ID environment variable is required"
    fi

    if ! command -v curl &> /dev/null; then
        error "curl is required but not installed"
    fi
    if ! command -v jq &> /dev/null; then
        error "jq is required but not installed"
    fi
}

cf_api() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"

    local url="https://api.cloudflare.com/client/v4${endpoint}"
    local args=(
        --silent
        --request "${method}"
        --header "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}"
        --header "Content-Type: application/json"
    )

    if [[ -n "${data}" ]]; then
        args+=(--data "${data}")
    fi

    local response
    response=$(curl "${args[@]}" "${url}")

    # Check for API errors
    local success
    success=$(echo "${response}" | jq -r '.success')
    if [[ "${success}" != "true" ]]; then
        local errors
        errors=$(echo "${response}" | jq -r '.errors')
        log "API Error: ${errors}"
        log "Full response: ${response}"
        return 1
    fi

    echo "${response}"
}

# =============================================================================
# STEP 1: Create Cloudflare Tunnels
# =============================================================================
# API: POST /accounts/{account_id}/cfd_tunnel
# Docs: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/
# =============================================================================

create_tunnels() {
    log "=========================================="
    log "STEP 1: Creating Cloudflare Tunnels"
    log "=========================================="

    declare -gA TUNNEL_IDS
    declare -gA TUNNEL_TOKENS

    for env in "${ENVIRONMENTS[@]}"; do
        local tunnel_name="eks-${env}-tunnel"
        log "Creating tunnel: ${tunnel_name}"

        local response
        response=$(cf_api POST "/accounts/${CLOUDFLARE_ACCOUNT_ID}/cfd_tunnel" "{
            \"name\": \"${tunnel_name}\",
            \"config_src\": \"cloudflare\"
        }")

        local tunnel_id
        tunnel_id=$(echo "${response}" | jq -r '.result.id')
        local tunnel_token
        tunnel_token=$(echo "${response}" | jq -r '.result.token')

        if [[ -z "${tunnel_id}" || "${tunnel_id}" == "null" ]]; then
            error "Failed to create tunnel for ${env}"
        fi

        TUNNEL_IDS["${env}"]="${tunnel_id}"
        TUNNEL_TOKENS["${env}"]="${tunnel_token}"

        log "  Created tunnel: ${tunnel_id}"

        # Save tunnel info
        echo "${tunnel_id}" > "${OUTPUT_DIR}/tunnel-${env}-id.txt"
        echo "${tunnel_token}" > "${OUTPUT_DIR}/tunnel-${env}-token.txt"
    done

    log "All tunnels created successfully"
}

# =============================================================================
# STEP 2: Configure Tunnel Ingress Rules
# =============================================================================
# API: PUT /accounts/{account_id}/cfd_tunnel/{tunnel_id}/configurations
# Docs: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/
# =============================================================================

configure_tunnels() {
    log "=========================================="
    log "STEP 2: Configuring Tunnel Ingress Rules"
    log "=========================================="

    for env in "${ENVIRONMENTS[@]}"; do
        local tunnel_id="${TUNNEL_IDS[${env}]}"
        local hostname="${ENV_HOSTNAMES[${env}]}"
        local service="${ENV_SERVICES[${env}]}"

        log "Configuring tunnel ${tunnel_id} for ${env}"
        log "  Hostname: ${hostname}"
        log "  Service: ${service}"

        local response
        response=$(cf_api PUT "/accounts/${CLOUDFLARE_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" "{
            \"config\": {
                \"ingress\": [
                    {
                        \"hostname\": \"${hostname}\",
                        \"service\": \"${service}\",
                        \"originRequest\": {
                            \"noTLSVerify\": false,
                            \"connectTimeout\": \"30s\",
                            \"httpHostHeader\": \"${hostname}\"
                        }
                    },
                    {
                        \"service\": \"http_status:404\"
                    }
                ]
            }
        }")

        log "  Tunnel ${env} configured successfully"
    done
}

# =============================================================================
# STEP 3: Create Health Monitors
# =============================================================================
# API: POST /accounts/{account_id}/load_balancers/monitors
# Docs: https://developers.cloudflare.com/load-balancing/monitors/create-monitor/
# =============================================================================

create_monitors() {
    log "=========================================="
    log "STEP 3: Creating Health Monitors"
    log "=========================================="

    declare -gA MONITOR_IDS

    for env in "${ENVIRONMENTS[@]}"; do
        local hostname="${ENV_HOSTNAMES[${env}]}"
        log "Creating health monitor for ${env} (${hostname})"

        local response
        response=$(cf_api POST "/accounts/${CLOUDFLARE_ACCOUNT_ID}/load_balancers/monitors" "{
            \"type\": \"http\",
            \"description\": \"Health monitor for ${env} environment\",
            \"method\": \"GET\",
            \"path\": \"${HEALTH_CHECK_PATH}\",
            \"port\": 80,
            \"timeout\": 5,
            \"retries\": 2,
            \"interval\": 60,
            \"expected_codes\": \"2xx\",
            \"follow_redirects\": true,
            \"allow_insecure\": false,
            \"consecutive_up\": 2,
            \"consecutive_down\": 2,
            \"header\": {
                \"Host\": [\"${hostname}\"]
            }
        }")

        local monitor_id
        monitor_id=$(echo "${response}" | jq -r '.result.id')

        if [[ -z "${monitor_id}" || "${monitor_id}" == "null" ]]; then
            error "Failed to create monitor for ${env}"
        fi

        MONITOR_IDS["${env}"]="${monitor_id}"
        log "  Created monitor: ${monitor_id}"

        # Save monitor ID
        echo "${monitor_id}" > "${OUTPUT_DIR}/monitor-${env}-id.txt"
    done

    log "All monitors created successfully"
}

# =============================================================================
# STEP 4: Create Origin Pools
# =============================================================================
# API: POST /accounts/{account_id}/load_balancers/pools
# Docs: https://developers.cloudflare.com/api/resources/load_balancers/subresources/pools/methods/create/
#
# Note: For tunnel origins, we use the tunnel's UUID as a virtual origin
# The origin address format for tunnels is: <tunnel-id>.cfargotunnel.com
# =============================================================================

create_pools() {
    log "=========================================="
    log "STEP 4: Creating Origin Pools"
    log "=========================================="

    declare -gA POOL_IDS

    for env in "${ENVIRONMENTS[@]}"; do
        local tunnel_id="${TUNNEL_IDS[${env}]}"
        local monitor_id="${MONITOR_IDS[${env}]}"
        local hostname="${ENV_HOSTNAMES[${env}]}"

        log "Creating origin pool for ${env}"
        log "  Tunnel ID: ${tunnel_id}"
        log "  Monitor ID: ${monitor_id}"

        # For Cloudflare Tunnels, the origin address is the tunnel UUID with .cfargotunnel.com
        local origin_address="${tunnel_id}.cfargotunnel.com"

        local response
        response=$(cf_api POST "/accounts/${CLOUDFLARE_ACCOUNT_ID}/load_balancers/pools" "{
            \"name\": \"${env}-pool\",
            \"description\": \"Origin pool for ${env} environment via Cloudflare Tunnel\",
            \"enabled\": true,
            \"minimum_origins\": 1,
            \"monitor\": \"${monitor_id}\",
            \"check_regions\": [\"WNAM\", \"ENAM\", \"WEU\"],
            \"origins\": [
                {
                    \"name\": \"${env}-tunnel-origin\",
                    \"address\": \"${origin_address}\",
                    \"enabled\": true,
                    \"weight\": 1,
                    \"header\": {
                        \"Host\": [\"${hostname}\"]
                    }
                }
            ],
            \"origin_steering\": {
                \"policy\": \"random\"
            },
            \"notification_filter\": {
                \"origin\": {
                    \"disable\": false
                },
                \"pool\": {
                    \"disable\": false
                }
            }
        }")

        local pool_id
        pool_id=$(echo "${response}" | jq -r '.result.id')

        if [[ -z "${pool_id}" || "${pool_id}" == "null" ]]; then
            error "Failed to create pool for ${env}"
        fi

        POOL_IDS["${env}"]="${pool_id}"
        log "  Created pool: ${pool_id}"

        # Save pool ID
        echo "${pool_id}" > "${OUTPUT_DIR}/pool-${env}-id.txt"
    done

    log "All pools created successfully"
}

# =============================================================================
# STEP 5: Create Load Balancer
# =============================================================================
# API: POST /zones/{zone_id}/load_balancers
# Docs: https://developers.cloudflare.com/load-balancing/load-balancers/create-load-balancer/
#
# Note: Load balancers are zone-level resources, not account-level
# We create one load balancer with rules to route based on hostname
# =============================================================================

create_load_balancer() {
    log "=========================================="
    log "STEP 5: Creating Load Balancer"
    log "=========================================="

    local lb_name="lb.${DOMAIN}"
    log "Creating load balancer: ${lb_name}"

    # Build the pools array and rules
    local default_pools="[\"${POOL_IDS[prod]}\", \"${POOL_IDS[staging]}\", \"${POOL_IDS[dev]}\"]"
    local fallback_pool="${POOL_IDS[prod]}"

    local response
    response=$(cf_api POST "/zones/${CLOUDFLARE_ZONE_ID}/load_balancers" "{
        \"name\": \"${lb_name}\",
        \"description\": \"EKS Load Balancer with environment routing\",
        \"enabled\": true,
        \"proxied\": true,
        \"ttl\": 30,
        \"fallback_pool\": \"${fallback_pool}\",
        \"default_pools\": ${default_pools},
        \"steering_policy\": \"off\",
        \"session_affinity\": \"cookie\",
        \"session_affinity_ttl\": 1800,
        \"session_affinity_attributes\": {
            \"samesite\": \"Auto\",
            \"secure\": \"Auto\",
            \"drain_duration\": 60,
            \"zero_downtime_failover\": \"sticky\"
        },
        \"adaptive_routing\": {
            \"failover_across_pools\": true
        },
        \"rules\": [
            {
                \"name\": \"Route to dev\",
                \"condition\": \"http.host eq \\\"${ENV_HOSTNAMES[dev]}\\\"\",
                \"disabled\": false,
                \"priority\": 1,
                \"overrides\": {
                    \"default_pools\": [\"${POOL_IDS[dev]}\"],
                    \"fallback_pool\": \"${POOL_IDS[dev]}\"
                }
            },
            {
                \"name\": \"Route to staging\",
                \"condition\": \"http.host eq \\\"${ENV_HOSTNAMES[staging]}\\\"\",
                \"disabled\": false,
                \"priority\": 2,
                \"overrides\": {
                    \"default_pools\": [\"${POOL_IDS[staging]}\"],
                    \"fallback_pool\": \"${POOL_IDS[staging]}\"
                }
            },
            {
                \"name\": \"Route to prod\",
                \"condition\": \"http.host eq \\\"${ENV_HOSTNAMES[prod]}\\\"\",
                \"disabled\": false,
                \"priority\": 3,
                \"overrides\": {
                    \"default_pools\": [\"${POOL_IDS[prod]}\"],
                    \"fallback_pool\": \"${POOL_IDS[prod]}\"
                }
            }
        ]
    }")

    local lb_id
    lb_id=$(echo "${response}" | jq -r '.result.id')

    if [[ -z "${lb_id}" || "${lb_id}" == "null" ]]; then
        error "Failed to create load balancer"
    fi

    log "Created load balancer: ${lb_id}"
    echo "${lb_id}" > "${OUTPUT_DIR}/load-balancer-id.txt"
}

# =============================================================================
# STEP 6: Create DNS Records
# =============================================================================
# Create CNAME records pointing to the load balancer
# =============================================================================

create_dns_records() {
    log "=========================================="
    log "STEP 6: Creating DNS Records"
    log "=========================================="

    local lb_name="lb.${DOMAIN}"

    for env in "${ENVIRONMENTS[@]}"; do
        local hostname="${ENV_HOSTNAMES[${env}]}"
        local subdomain="${hostname%%.*}"

        log "Creating DNS record for ${hostname} -> ${lb_name}"

        # Check if record already exists
        local existing
        existing=$(cf_api GET "/zones/${CLOUDFLARE_ZONE_ID}/dns_records?name=${hostname}&type=CNAME" 2>/dev/null || echo '{"result":[]}')
        local existing_id
        existing_id=$(echo "${existing}" | jq -r '.result[0].id // empty')

        if [[ -n "${existing_id}" ]]; then
            log "  DNS record already exists, updating..."
            cf_api PUT "/zones/${CLOUDFLARE_ZONE_ID}/dns_records/${existing_id}" "{
                \"type\": \"CNAME\",
                \"name\": \"${subdomain}\",
                \"content\": \"${lb_name}\",
                \"ttl\": 1,
                \"proxied\": true
            }" > /dev/null
        else
            cf_api POST "/zones/${CLOUDFLARE_ZONE_ID}/dns_records" "{
                \"type\": \"CNAME\",
                \"name\": \"${subdomain}\",
                \"content\": \"${lb_name}\",
                \"ttl\": 1,
                \"proxied\": true
            }" > /dev/null
        fi

        log "  DNS record created/updated for ${hostname}"
    done
}

# =============================================================================
# STEP 7: Generate Kubernetes Manifests
# =============================================================================

generate_k8s_manifests() {
    log "=========================================="
    log "STEP 7: Generating Kubernetes Manifests"
    log "=========================================="

    for env in "${ENVIRONMENTS[@]}"; do
        local tunnel_token="${TUNNEL_TOKENS[${env}]}"
        local manifest_file="${OUTPUT_DIR}/cloudflared-${env}.yaml"

        log "Generating manifest for ${env}: ${manifest_file}"

        cat > "${manifest_file}" << EOF
# =============================================================================
# Cloudflared Deployment for ${env} Environment
# =============================================================================
# Deploy to namespace: ${env}
# Tunnel: eks-${env}-tunnel
# Generated: $(date -Iseconds)
# =============================================================================

---
apiVersion: v1
kind: Namespace
metadata:
  name: ${env}
  labels:
    name: ${env}
    environment: ${env}

---
apiVersion: v1
kind: Secret
metadata:
  name: cloudflared-tunnel-token
  namespace: ${env}
  labels:
    app: cloudflared
    environment: ${env}
type: Opaque
stringData:
  token: "${tunnel_token}"

---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cloudflared
  namespace: ${env}
  labels:
    app: cloudflared
    environment: ${env}
spec:
  replicas: 2
  selector:
    matchLabels:
      app: cloudflared
      environment: ${env}
  template:
    metadata:
      labels:
        app: cloudflared
        environment: ${env}
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/port: "2000"
    spec:
      containers:
        - name: cloudflared
          image: cloudflare/cloudflared:latest
          args:
            - tunnel
            - --no-autoupdate
            - --metrics
            - 0.0.0.0:2000
            - run
            - --token
            - \$(TUNNEL_TOKEN)
          env:
            - name: TUNNEL_TOKEN
              valueFrom:
                secretKeyRef:
                  name: cloudflared-tunnel-token
                  key: token
          ports:
            - containerPort: 2000
              name: metrics
              protocol: TCP
          resources:
            requests:
              memory: "64Mi"
              cpu: "100m"
            limits:
              memory: "256Mi"
              cpu: "500m"
          livenessProbe:
            httpGet:
              path: /ready
              port: 2000
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 3
          readinessProbe:
            httpGet:
              path: /ready
              port: 2000
            initialDelaySeconds: 5
            periodSeconds: 5
            failureThreshold: 3
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            runAsUser: 65532
            capabilities:
              drop:
                - ALL
      securityContext:
        fsGroup: 65532
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                labelSelector:
                  matchLabels:
                    app: cloudflared
                    environment: ${env}
                topologyKey: kubernetes.io/hostname
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app: cloudflared
              environment: ${env}

---
apiVersion: v1
kind: Service
metadata:
  name: cloudflared-metrics
  namespace: ${env}
  labels:
    app: cloudflared
    environment: ${env}
spec:
  selector:
    app: cloudflared
    environment: ${env}
  ports:
    - name: metrics
      port: 2000
      targetPort: 2000
      protocol: TCP
  type: ClusterIP

---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: cloudflared-pdb
  namespace: ${env}
  labels:
    app: cloudflared
    environment: ${env}
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: cloudflared
      environment: ${env}
EOF

        log "  Generated: ${manifest_file}"
    done

    # Generate a combined manifest
    log "Generating combined manifest..."
    cat "${OUTPUT_DIR}"/cloudflared-*.yaml > "${OUTPUT_DIR}/cloudflared-all.yaml"
    log "  Generated: ${OUTPUT_DIR}/cloudflared-all.yaml"
}

# =============================================================================
# STEP 8: Generate Summary
# =============================================================================

generate_summary() {
    log "=========================================="
    log "STEP 8: Deployment Summary"
    log "=========================================="

    local summary_file="${OUTPUT_DIR}/deployment-summary.md"

    cat > "${summary_file}" << EOF
# Cloudflare Load Balancer Deployment Summary

Generated: $(date -Iseconds)

## Tunnels Created

| Environment | Tunnel ID | Hostname |
|-------------|-----------|----------|
| dev | ${TUNNEL_IDS[dev]} | ${ENV_HOSTNAMES[dev]} |
| staging | ${TUNNEL_IDS[staging]} | ${ENV_HOSTNAMES[staging]} |
| prod | ${TUNNEL_IDS[prod]} | ${ENV_HOSTNAMES[prod]} |

## Health Monitors Created

| Environment | Monitor ID |
|-------------|------------|
| dev | ${MONITOR_IDS[dev]} |
| staging | ${MONITOR_IDS[staging]} |
| prod | ${MONITOR_IDS[prod]} |

## Origin Pools Created

| Environment | Pool ID |
|-------------|---------|
| dev | ${POOL_IDS[dev]} |
| staging | ${POOL_IDS[staging]} |
| prod | ${POOL_IDS[prod]} |

## Load Balancer

- Name: lb.${DOMAIN}
- ID: $(cat "${OUTPUT_DIR}/load-balancer-id.txt")

## DNS Configuration

| Hostname | Target |
|----------|--------|
| ${ENV_HOSTNAMES[dev]} | lb.${DOMAIN} (CNAME, Proxied) |
| ${ENV_HOSTNAMES[staging]} | lb.${DOMAIN} (CNAME, Proxied) |
| ${ENV_HOSTNAMES[prod]} | lb.${DOMAIN} (CNAME, Proxied) |

## Kubernetes Deployment

Apply the manifests to your EKS cluster:

\`\`\`bash
# Apply all environments at once
kubectl apply -f ${OUTPUT_DIR}/cloudflared-all.yaml

# Or apply individually
kubectl apply -f ${OUTPUT_DIR}/cloudflared-dev.yaml
kubectl apply -f ${OUTPUT_DIR}/cloudflared-staging.yaml
kubectl apply -f ${OUTPUT_DIR}/cloudflared-prod.yaml
\`\`\`

## Verification Commands

\`\`\`bash
# Check tunnel status in Cloudflare dashboard or via API
curl -s -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
  "https://api.cloudflare.com/client/v4/accounts/\${CLOUDFLARE_ACCOUNT_ID}/cfd_tunnel" | jq

# Check cloudflared pods in each namespace
kubectl get pods -n dev -l app=cloudflared
kubectl get pods -n staging -l app=cloudflared
kubectl get pods -n prod -l app=cloudflared

# Check load balancer health
curl -s -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
  "https://api.cloudflare.com/client/v4/accounts/\${CLOUDFLARE_ACCOUNT_ID}/load_balancers/pools" | jq '.result[] | {name, healthy}'
\`\`\`

## Cleanup Commands

\`\`\`bash
# Delete load balancer
curl -X DELETE -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
  "https://api.cloudflare.com/client/v4/zones/\${CLOUDFLARE_ZONE_ID}/load_balancers/$(cat "${OUTPUT_DIR}/load-balancer-id.txt")"

# Delete pools
for env in dev staging prod; do
  curl -X DELETE -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
    "https://api.cloudflare.com/client/v4/accounts/\${CLOUDFLARE_ACCOUNT_ID}/load_balancers/pools/\$(cat ${OUTPUT_DIR}/pool-\${env}-id.txt)"
done

# Delete monitors
for env in dev staging prod; do
  curl -X DELETE -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
    "https://api.cloudflare.com/client/v4/accounts/\${CLOUDFLARE_ACCOUNT_ID}/load_balancers/monitors/\$(cat ${OUTPUT_DIR}/monitor-\${env}-id.txt)"
done

# Delete tunnels
for env in dev staging prod; do
  curl -X DELETE -H "Authorization: Bearer \${CLOUDFLARE_API_TOKEN}" \\
    "https://api.cloudflare.com/client/v4/accounts/\${CLOUDFLARE_ACCOUNT_ID}/cfd_tunnel/\$(cat ${OUTPUT_DIR}/tunnel-\${env}-id.txt)"
done

# Delete Kubernetes resources
kubectl delete -f ${OUTPUT_DIR}/cloudflared-all.yaml
\`\`\`
EOF

    log "Summary saved to: ${summary_file}"
    cat "${summary_file}"
}

# =============================================================================
# Main Execution
# =============================================================================

main() {
    log "=========================================="
    log "Cloudflare Load Balancer Deployment"
    log "=========================================="
    log "Domain: ${DOMAIN}"
    log "Environments: ${ENVIRONMENTS[*]}"
    log ""

    check_prerequisites

    create_tunnels
    configure_tunnels
    create_monitors
    create_pools
    create_load_balancer
    create_dns_records
    generate_k8s_manifests
    generate_summary

    log ""
    log "=========================================="
    log "Deployment Complete!"
    log "=========================================="
    log "Generated files in: ${OUTPUT_DIR}/"
    log ""
    log "Next steps:"
    log "1. Apply Kubernetes manifests: kubectl apply -f ${OUTPUT_DIR}/cloudflared-all.yaml"
    log "2. Verify tunnels are connected in Cloudflare dashboard"
    log "3. Test endpoints: curl https://${ENV_HOSTNAMES[dev]}/health"
}

main "$@"
