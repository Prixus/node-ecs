#!/usr/bin/env bash
# Post-deploy validation. Each subcommand exits non-zero on failure so it can
# be wired up as its own GitHub Actions step.
#
# Usage:
#   ./infra/validate.sh secrets  <region> [environment]
#   ./infra/validate.sh services <region> [environment]
#   ./infra/validate.sh alb      <region> [environment]
#   ./infra/validate.sh all      <region> [environment]   # runs all three
set -euo pipefail

CMD="${1:?'subcommand required: secrets | services | alb | all'}"
REGION="${2:?'region required'}"
ENV="${3:-production}"

# ---- Validators ----

validate_secret_attached() {
  # Verify SecretTargetAttachment populated the master secret with host/port/dbname.
  # Without this, the auto-gen secret would only contain {username, password}.
  local secret_name="$1"
  echo "  Checking secret has RDS connection info: ${secret_name}"
  local secret_json
  secret_json=$(aws secretsmanager get-secret-value \
    --secret-id "${secret_name}" \
    --region "${REGION}" \
    --query SecretString \
    --output text)

  for field in host port dbname; do
    if ! echo "${secret_json}" | grep -q "\"${field}\""; then
      echo "  FAIL: secret ${secret_name} missing field '${field}' — SecretTargetAttachment did not run" >&2
      return 1
    fi
  done
  echo "  PASS: ${secret_name} has username, password, host, port, dbname"
}

validate_service_stable() {
  # Wait for ECS to reach steady state. Fails fast if the deployment circuit
  # breaker trips on a broken image (DeploymentCircuitBreaker.Rollback=true).
  local service_name="$1"
  echo "  Waiting for ECS service to stabilise: ${service_name}"
  if ! aws ecs wait services-stable \
        --cluster "${ENV}-cluster" \
        --services "${service_name}" \
        --region "${REGION}"; then
    echo "  FAIL: ${service_name} did not stabilise within timeout" >&2
    return 1
  fi
  echo "  PASS: ${service_name} is stable"
}

validate_alb_health() {
  # Hit a real API route through the ALB — exercises the full path
  # (listener rule → target group → container → Prisma → RDS).
  local path="$1"
  local url="http://${ALB_DNS}${path}"
  echo "  Probing ${url}"
  local status
  status=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "${url}" || echo "000")
  if [ "${status}" != "200" ]; then
    echo "  FAIL: ${url} returned HTTP ${status} (expected 200)" >&2
    return 1
  fi
  echo "  PASS: ${url} returned 200"
}

# ---- Subcommands ----

run_secrets() {
  echo "==> Validating Secrets Manager"
  validate_secret_attached "${ENV}/users-service/master-credentials"
  validate_secret_attached "${ENV}/orders-service/master-credentials"
}

run_services() {
  echo "==> Validating ECS services"
  validate_service_stable users-service
  validate_service_stable orders-service
}

run_alb() {
  echo "==> Validating ALB endpoints"
  ALB_DNS=$(aws cloudformation describe-stacks \
    --stack-name "${ENV}-cluster" \
    --region "${REGION}" \
    --query "Stacks[0].Outputs[?OutputKey=='ALBDnsName'].OutputValue" \
    --output text)

  validate_alb_health "/api/v1/users"
  validate_alb_health "/api/v1/orders"

  echo ""
  echo "ALB URL: http://${ALB_DNS}"
}

# ---- Dispatch ----

case "${CMD}" in
  secrets)  run_secrets ;;
  services) run_services ;;
  alb)      run_alb ;;
  all)
    run_secrets
    echo ""
    run_services
    echo ""
    run_alb
    ;;
  *)
    echo "Unknown subcommand: ${CMD}" >&2
    echo "Usage: $0 {secrets|services|alb|all} <region> [environment]" >&2
    exit 1
    ;;
esac
