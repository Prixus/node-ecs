#!/usr/bin/env bash
# Tear down all CloudFormation stacks deployed by deploy.sh, in safe reverse order.
#
# Usage:
#   ./infra/teardown.sh <region> [environment] [--purge-secrets] [--purge-ecr] [--yes]
#
# Flags:
#   --purge-secrets  also force-delete Secrets Manager secrets (skips 7-day recovery window)
#   --purge-ecr      also delete ECR repositories (loses all pushed images)
#   --yes            skip the confirmation prompt (for CI use)
#
# Deletion order (reverse of creation, because of Fn::ImportValue references):
#   1. service stacks (users-service, orders-service)  — in parallel
#   2. rds stack
#   3. cluster stack
#   4. vpc stack
#   5. (optional) Secrets Manager secrets — force-deleted with no recovery window
#   6. (optional) ECR repositories — DeletionPolicy: Retain keeps them by default
set -euo pipefail

REGION="${1:?'region required'}"
ENV="${2:-production}"
shift 2 || true

PURGE_SECRETS=false
PURGE_ECR=false
ASSUME_YES=false
for arg in "$@"; do
  case "${arg}" in
    --purge-secrets) PURGE_SECRETS=true ;;
    --purge-ecr)     PURGE_ECR=true ;;
    --yes)           ASSUME_YES=true ;;
    *)               echo "Unknown flag: ${arg}" >&2; exit 1 ;;
  esac
done

confirm() {
  if [ "${ASSUME_YES}" = true ]; then return 0; fi
  echo ""
  echo "About to DELETE the following in ${REGION} (env: ${ENV}):"
  echo "  • Stacks: ${ENV}-users-service, ${ENV}-orders-service, ${ENV}-rds, ${ENV}-cluster, ${ENV}-vpc"
  [ "${PURGE_SECRETS}" = true ] && echo "  • Secrets Manager: ${ENV}/{users,orders}-service/* (force-deleted, no recovery)"
  [ "${PURGE_ECR}" = true ]     && echo "  • ECR repos: users-service, orders-service (with all images)"
  echo ""
  read -r -p "Type 'DELETE' to confirm: " response
  [ "${response}" = "DELETE" ] || { echo "Cancelled."; exit 1; }
}

delete_stack_async() {
  # Initiates deletion and returns immediately — does NOT wait.
  local stack_name="$1"
  echo "==> Deleting ${stack_name} (async)"
  aws cloudformation delete-stack --stack-name "${stack_name}" --region "${REGION}" \
    2>/dev/null || echo "    (stack ${stack_name} not found — skipping)"
}

wait_stack_deleted() {
  local stack_name="$1"
  echo "    Waiting for ${stack_name}…"
  if ! aws cloudformation wait stack-delete-complete \
        --stack-name "${stack_name}" --region "${REGION}" 2>/dev/null; then
    # 'wait' fails if the stack is already gone — that's success
    echo "    ${stack_name} deleted (or did not exist)"
    return 0
  fi
  echo "    ${stack_name} deleted"
}

confirm

# 1. Service stacks — independent, delete in parallel
echo ""
echo "STAGE 1/4: Service stacks (parallel)"
delete_stack_async "${ENV}-users-service"
delete_stack_async "${ENV}-orders-service"
wait_stack_deleted "${ENV}-users-service"
wait_stack_deleted "${ENV}-orders-service"

# 2. RDS — must be deleted before cluster (RDS SG references ECS SG which lives in cluster)
echo ""
echo "STAGE 2/4: RDS"
delete_stack_async "${ENV}-rds"
wait_stack_deleted "${ENV}-rds"

# 3. Cluster — must be deleted before VPC (uses VPC subnets, SGs)
echo ""
echo "STAGE 3/4: Cluster"
delete_stack_async "${ENV}-cluster"
wait_stack_deleted "${ENV}-cluster"

# 4. VPC — last, since everything imports from it
echo ""
echo "STAGE 4/4: VPC"
delete_stack_async "${ENV}-vpc"
wait_stack_deleted "${ENV}-vpc"

# 5. Optional: force-delete Secrets Manager secrets
if [ "${PURGE_SECRETS}" = true ]; then
  echo ""
  echo "Purging Secrets Manager secrets…"
  for SECRET in \
    "${ENV}/users-service/master-credentials" \
    "${ENV}/users-service/database-url" \
    "${ENV}/orders-service/master-credentials" \
    "${ENV}/orders-service/database-url"; do
    aws secretsmanager delete-secret \
      --secret-id "${SECRET}" \
      --force-delete-without-recovery \
      --region "${REGION}" 2>/dev/null \
      && echo "  ✓ ${SECRET}" \
      || echo "  - ${SECRET} (not found)"
  done
fi

# 6. Optional: delete ECR repositories (and all their images)
if [ "${PURGE_ECR}" = true ]; then
  echo ""
  echo "Purging ECR repositories…"
  for REPO in users-service orders-service; do
    aws ecr delete-repository \
      --repository-name "${REPO}" \
      --force \
      --region "${REGION}" 2>/dev/null \
      && echo "  ✓ ${REPO}" \
      || echo "  - ${REPO} (not found)"
  done
fi

echo ""
echo "====================================="
echo "Teardown complete."
[ "${PURGE_SECRETS}" = false ] && echo "Secrets Manager secrets remain in 7-day recovery window (use --purge-secrets to force)."
[ "${PURGE_ECR}" = false ]     && echo "ECR repos and images preserved (use --purge-ecr to remove)."
echo "====================================="
