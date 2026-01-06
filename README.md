# Cloudflare Load Balancer + Tunnels for EKS

This setup creates a Cloudflare Load Balancer with 3 tunnels routing to different namespaces in an EKS cluster.

## Architecture

```
                                    ┌─────────────────────────────────────┐
                                    │           Cloudflare Edge           │
                                    │                                     │
                                    │  ┌─────────────────────────────┐   │
    dev.domain.com ────────────────►│  │      Load Balancer          │   │
    staging.domain.com ────────────►│  │  (URL-based routing rules)  │   │
    app.domain.com ────────────────►│  └──────────┬──────────────────┘   │
                                    │             │                       │
                                    │    ┌────────┴────────┐              │
                                    │    │  Origin Pools   │              │
                                    │    ├─────┬─────┬─────┤              │
                                    │    │ dev │stag │prod │              │
                                    │    └──┬──┴──┬──┴──┬──┘              │
                                    │       │     │     │                 │
                                    │  Health Monitors                    │
                                    └───────┼─────┼─────┼─────────────────┘
                                            │     │     │
                    ┌───────────────────────┘     │     └───────────────────────┐
                    │                             │                             │
                    ▼                             ▼                             ▼
           ┌───────────────┐             ┌───────────────┐             ┌───────────────┐
           │  Dev Tunnel   │             │ Staging Tunnel│             │  Prod Tunnel  │
           │(cloudflared)  │             │ (cloudflared) │             │ (cloudflared) │
           └───────┬───────┘             └───────┬───────┘             └───────┬───────┘
                   │                             │                             │
    ═══════════════╪═════════════════════════════╪═════════════════════════════╪═══════════════
                   │                    EKS Cluster                            │
                   │                             │                             │
           ┌───────▼───────┐             ┌───────▼───────┐             ┌───────▼───────┐
           │  Namespace:   │             │  Namespace:   │             │  Namespace:   │
           │     dev       │             │   staging     │             │     prod      │
           │               │             │               │             │               │
           │ app-service   │             │ app-service   │             │ app-service   │
           │  :80/health   │             │  :80/health   │             │  :80/health   │
           └───────────────┘             └───────────────┘             └───────────────┘
```

## API Call Sequence

Based on [Cloudflare API Documentation](https://developers.cloudflare.com/api/):

### Step 1: Create Tunnels
**API**: `POST /accounts/{account_id}/cfd_tunnel`
**Docs**: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/

```bash
curl "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/cfd_tunnel" \
  --request POST \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "name": "eks-dev-tunnel",
    "config_src": "cloudflare"
  }'
```

**Response** (save the `id` and `token`):
```json
{
  "success": true,
  "result": {
    "id": "c1744f8b-faa1-48a4-9e5c-02ac921467fa",
    "name": "eks-dev-tunnel",
    "token": "eyJhIjoiN...<base64-encoded-token>",
    "credentials_file": {
      "AccountTag": "...",
      "TunnelID": "...",
      "TunnelSecret": "..."
    }
  }
}
```

### Step 2: Configure Tunnel Ingress
**API**: `PUT /accounts/{account_id}/cfd_tunnel/{tunnel_id}/configurations`
**Docs**: https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/

```bash
curl "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" \
  --request PUT \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "config": {
      "ingress": [
        {
          "hostname": "dev.example.com",
          "service": "http://app-service.dev.svc.cluster.local:80",
          "originRequest": {
            "connectTimeout": "30s",
            "httpHostHeader": "dev.example.com"
          }
        },
        {
          "service": "http_status:404"
        }
      ]
    }
  }'
```

### Step 3: Create Health Monitors
**API**: `POST /accounts/{account_id}/load_balancers/monitors`
**Docs**: https://developers.cloudflare.com/load-balancing/monitors/create-monitor/

```bash
curl "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/load_balancers/monitors" \
  --request POST \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "type": "http",
    "description": "Health monitor for dev environment",
    "method": "GET",
    "path": "/health",
    "port": 80,
    "timeout": 5,
    "retries": 2,
    "interval": 60,
    "expected_codes": "2xx",
    "follow_redirects": true,
    "consecutive_up": 2,
    "consecutive_down": 2,
    "header": {
      "Host": ["dev.example.com"]
    }
  }'
```

**Response** (save the `id`):
```json
{
  "success": true,
  "result": {
    "id": "f1aba936b94213e5b8dca0c0dbf1f9cc",
    "type": "http",
    "description": "Health monitor for dev environment"
  }
}
```

### Step 4: Create Origin Pools
**API**: `POST /accounts/{account_id}/load_balancers/pools`
**Docs**: https://developers.cloudflare.com/api/resources/load_balancers/subresources/pools/methods/create/

```bash
curl "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/load_balancers/pools" \
  --request POST \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "name": "dev-pool",
    "description": "Origin pool for dev environment via Cloudflare Tunnel",
    "enabled": true,
    "minimum_origins": 1,
    "monitor": "<MONITOR_ID>",
    "check_regions": ["WNAM", "ENAM", "WEU"],
    "origins": [
      {
        "name": "dev-tunnel-origin",
        "address": "<TUNNEL_ID>.cfargotunnel.com",
        "enabled": true,
        "weight": 1,
        "header": {
          "Host": ["dev.example.com"]
        }
      }
    ],
    "origin_steering": {
      "policy": "random"
    }
  }'
```

**Response** (save the `id`):
```json
{
  "success": true,
  "result": {
    "id": "17b5962d775c646f3f9725cbc7a53df4",
    "name": "dev-pool"
  }
}
```

### Step 5: Create Load Balancer
**API**: `POST /zones/{zone_id}/load_balancers`
**Docs**: https://developers.cloudflare.com/load-balancing/load-balancers/create-load-balancer/

```bash
curl "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/load_balancers" \
  --request POST \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "name": "lb.example.com",
    "description": "EKS Load Balancer with environment routing",
    "enabled": true,
    "proxied": true,
    "ttl": 30,
    "fallback_pool": "<PROD_POOL_ID>",
    "default_pools": ["<PROD_POOL_ID>", "<STAGING_POOL_ID>", "<DEV_POOL_ID>"],
    "steering_policy": "off",
    "session_affinity": "cookie",
    "session_affinity_ttl": 1800,
    "adaptive_routing": {
      "failover_across_pools": true
    },
    "rules": [
      {
        "name": "Route to dev",
        "condition": "http.host eq \"dev.example.com\"",
        "disabled": false,
        "priority": 1,
        "overrides": {
          "default_pools": ["<DEV_POOL_ID>"],
          "fallback_pool": "<DEV_POOL_ID>"
        }
      },
      {
        "name": "Route to staging",
        "condition": "http.host eq \"staging.example.com\"",
        "disabled": false,
        "priority": 2,
        "overrides": {
          "default_pools": ["<STAGING_POOL_ID>"],
          "fallback_pool": "<STAGING_POOL_ID>"
        }
      },
      {
        "name": "Route to prod",
        "condition": "http.host eq \"app.example.com\"",
        "disabled": false,
        "priority": 3,
        "overrides": {
          "default_pools": ["<PROD_POOL_ID>"],
          "fallback_pool": "<PROD_POOL_ID>"
        }
      }
    ]
  }'
```

### Step 6: Create DNS Records
**API**: `POST /zones/{zone_id}/dns_records`

```bash
# For each hostname (dev, staging, app)
curl "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records" \
  --request POST \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --json '{
    "type": "CNAME",
    "name": "dev",
    "content": "lb.example.com",
    "ttl": 1,
    "proxied": true
  }'
```

## Quick Start

### Prerequisites
- Cloudflare API Token with permissions:
  - `Cloudflare Tunnel Write`
  - `Load Balancing: Monitors and Pools Write`
  - `Load Balancers Write`
  - `DNS Write`
- `curl` and `jq` installed
- `kubectl` configured for your EKS cluster

### Automated Deployment

```bash
# Set environment variables
export CLOUDFLARE_API_TOKEN="your-api-token"
export CLOUDFLARE_ACCOUNT_ID="your-account-id"
export CLOUDFLARE_ZONE_ID="your-zone-id"
export DOMAIN="example.com"

# Run the deployment script
chmod +x deploy-cloudflare-lb.sh
./deploy-cloudflare-lb.sh

# Apply Kubernetes manifests
kubectl apply -f generated/cloudflared-all.yaml
```

### Manual Deployment with Kustomize

```bash
# After creating tunnels via API, update the tokens in each overlay
# Edit k8s/overlays/{dev,staging,prod}/kustomization.yaml

# Deploy to each environment
kubectl apply -k k8s/overlays/dev
kubectl apply -k k8s/overlays/staging
kubectl apply -k k8s/overlays/prod
```

## File Structure

```
cloudflare-setup/
├── deploy-cloudflare-lb.sh      # Automated deployment script
├── README.md                     # This documentation
├── k8s/
│   ├── cloudflared-template.yaml # Standalone template
│   ├── base/                     # Kustomize base
│   │   ├── kustomization.yaml
│   │   ├── deployment.yaml
│   │   ├── service.yaml
│   │   └── pdb.yaml
│   └── overlays/                 # Per-environment configs
│       ├── dev/
│       │   ├── kustomization.yaml
│       │   └── namespace.yaml
│       ├── staging/
│       │   ├── kustomization.yaml
│       │   └── namespace.yaml
│       └── prod/
│           ├── kustomization.yaml
│           └── namespace.yaml
└── generated/                    # Output from deploy script
    ├── cloudflared-{env}.yaml    # Per-env manifests
    ├── cloudflared-all.yaml      # Combined manifest
    ├── tunnel-{env}-*.txt        # Tunnel IDs and tokens
    ├── monitor-{env}-id.txt      # Monitor IDs
    ├── pool-{env}-id.txt         # Pool IDs
    ├── load-balancer-id.txt      # LB ID
    └── deployment-summary.md     # Summary report
```

## Verification

### Check Tunnel Status
```bash
# Via API
curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/cfd_tunnel" \
  | jq '.result[] | {name, status}'

# In Kubernetes
kubectl get pods -n dev -l app=cloudflared
kubectl logs -n dev -l app=cloudflared --tail=50
```

### Check Pool Health
```bash
curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/load_balancers/pools" \
  | jq '.result[] | {name, healthy}'
```

### Test Endpoints
```bash
curl -I https://dev.example.com/health
curl -I https://staging.example.com/health
curl -I https://app.example.com/health
```

## Troubleshooting

### Tunnel Not Connecting
1. Check cloudflared logs: `kubectl logs -n <namespace> -l app=cloudflared`
2. Verify the tunnel token is correct
3. Ensure outbound connectivity on port 7844 (QUIC) or 443 (HTTPS fallback)

### Health Checks Failing
1. Verify the `/health` endpoint is accessible within the cluster
2. Check the Host header matches the expected hostname
3. Review monitor settings in Cloudflare dashboard

### Load Balancer Rules Not Working
1. Verify DNS records point to the load balancer
2. Check rule conditions match the exact hostname
3. Ensure pools are healthy and enabled

## API Documentation Sources

- [Cloudflare Tunnel API](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel-api/)
- [Load Balancer API](https://developers.cloudflare.com/api/resources/load_balancers/)
- [Pools API](https://developers.cloudflare.com/api/resources/load_balancers/subresources/pools/methods/create/)
- [Monitors API](https://developers.cloudflare.com/load-balancing/monitors/create-monitor/)
- [Kubernetes Deployment Guide](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/deployment-guides/kubernetes/)
