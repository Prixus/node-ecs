---
name: aws-infra-best-practices
description: Use this skill when working on ECS, RDS, ALB, Secrets Manager, or CloudFormation infrastructure for this project. Covers cross-cutting concerns (deploy/teardown order, secret rotation, IAM roles), and concrete gotchas observed in this codebase (URL-encoded passwords, Prisma engine binaries, listener-rule routing, deployment circuit breaker). Trigger whenever editing infra/*.yml, services/*/infra/*.yml, deploy.sh, validate.sh, or teardown.sh — or when answering questions about how the AWS pieces fit together. Skip for non-AWS code changes.
---

# AWS infrastructure best practices for this project

This codebase deploys two Node.js + Prisma microservices on **ECS Fargate** behind an **ALB**, backed by two **RDS PostgreSQL** instances, with secrets managed by **Secrets Manager**. The patterns below were learned the hard way during initial bootstrap. They are codified here so future iterations don't relearn them.

## When this skill applies

Apply this skill when:
- editing `infra/*.yml` or `services/*/infra/*.yml` (CloudFormation templates)
- editing `infra/deploy.sh`, `infra/validate.sh`, `infra/teardown.sh`
- editing the `Dockerfile` or `.github/workflows/*.yml`
- diagnosing AWS deploy failures (CFN errors, ECS task circuit-breaker trips, Prisma startup errors)
- adding new ECS services, RDS instances, or ALB listener rules to this project

Skip when working in `src/` outside of `config.ts` and `prisma.ts`.

## ECS Fargate

### Health and replacement
- **Two independent health checks are intentional**: the container `HealthCheck` (exec from inside the task) catches "process wedged but socket bound"; the ALB target group `HealthCheck` (network probe from outside) catches "process fine but networking broken." Either one failing → ECS replaces the task.
- **`StartPeriod: 60` and `HealthCheckGracePeriodSeconds: 60` are essential here** because the container CMD runs `prisma migrate deploy && node dist/index.js` — migrations can take 5–30s on cold start. Without grace periods, ECS kills the task before it ever listens.
- **`DeploymentCircuitBreaker.Rollback: true`** is set on both services. A broken image fails the deploy in ~5 minutes (not an infinite restart loop). On a *first* deploy there's nothing to roll back to, so the stack fails with `CIRCUIT_BREAKER` — actual failure reason is always in CloudWatch Logs, not the CFN event.
- **`MinimumHealthyPercent: 100, MaximumPercent: 200`** = zero-downtime rolling deploys at the cost of briefly running 4 tasks instead of 2. Acceptable cost on Fargate per-second billing.

### Networking
- **Inter-service traffic uses ECS Service Connect** via Cloud Map namespace `my-platform.local`. Orders-service calls `http://users-service:3000` — never the public ALB. Cheaper, lower latency, no ALB request charges for east-west traffic.
- **`AssignPublicIp: DISABLED`** with `awsvpc` mode: tasks live in private subnets, only the ALB is internet-facing. Tasks egress through NAT.
- **Fargate cannot scale to zero with auto-warmup**. There's no native "request triggers task start" mechanism — that's App Runner / Lambda territory. For idle savings use EventBridge schedule (cron-based scale-down outside work hours).

## RDS PostgreSQL

### Secrets pattern (the non-obvious part)
For each service, `infra/rds.yml` creates **two** Secrets Manager secrets:

1. **`${env}/{svc}-service/master-credentials`** — auto-generated via `GenerateSecretString` (with `ExcludePunctuation: true`). RDS reads username/password via `{{resolve:secretsmanager:${UsersMasterSecret}::password}}`. `SecretTargetAttachment` augments this secret with `{host, port, dbname, engine, dbInstanceIdentifier}` *after* the RDS instance exists.
2. **`${env}/{svc}-service/database-url`** — a plain `postgresql://...` connection string built from secret #1 at CFN processing time (the `{{resolve:...}}` resolves to the actual password). **This** is what ECS injects into the task as `DATABASE_URL`.

### Rules for auto-generated passwords
- **Always use `ExcludePunctuation: true`** for any password that will be embedded in a URL. The default character set produces `?`, `#`, `[`, `]` etc. which break Prisma's URL parser with `P1013: invalid port number`. Manual `ExcludeCharacters` lists *will* miss something; the alphanumeric-only flag is the only safe default.
- **`GenerateSecretString` only fires on resource CREATE**, never on update. Stack updates leave the password value untouched. To rotate, either: (a) configure `AWS::SecretsManager::RotationSchedule` with a rotation Lambda, or (b) delete and recreate the secret resource.
- **The 7-day soft-delete window blocks immediate re-creation**: if you delete a secret and CFN tries to recreate one with the same name, it fails with "secret with this name is scheduled for deletion." Use `aws secretsmanager delete-secret --force-delete-without-recovery` during iterative deploys.

### Engine and networking
- **Use major version only**: `EngineVersion: '16'`, not `'16.1'`. AWS deprecates minor versions over time; major-only lets RDS pick the latest available.
- **Dedicated DB subnets** (not the ECS private subnets) with no IGW/NAT route. The RDS SG additionally restricts inbound `:5432` to the ECS SG only. Two layers of isolation: subnet routing + security group.
- **`DeletionPolicy: Snapshot` vs `Delete`**: this project uses `Delete` because it's a dev/test setup. Production should use `Snapshot` so accidental stack delete keeps the data.

## ALB

### Listener rules and routing
- **The default listener action returns 404** with `{"error":"route not found"}` — only paths matching an explicit listener rule reach a target group. This is a feature: by default nothing is exposed to the public internet.
- **`/health` does not route via the public ALB**. The target group probes the task's *internal IP* on `:3000/health` to decide task health; the public listener has no rule mapping `/health` to anything. Smoke tests through the public ALB must hit `/api/v1/users` / `/api/v1/orders` (which also exercises the DB path — better signal anyway).
- **Listener rule priorities must be unique per listener**. Current allocation: users-service=10, orders-service=20. Leave gaps (10, 20, 30...) so future rules can be inserted between without renumbering.
- **One ALB serves both services via path-based routing** (`/api/v1/users*`, `/api/v1/orders*`). Per-service NLBs or ALBs would be ~$25/month each — pooling is the right call for cost. The price: one ALB = single point of failure for both services (multi-AZ helps).

## CloudFormation patterns

### Deploy order
`deploy.sh` enforces creation order because of `Fn::ImportValue` chains:
```
vpc → cluster (imports VPC) → rds (imports VPC + cluster SG) → ECR push → users-service + orders-service (import all of the above)
```

### Delete order (reverse)
`teardown.sh` enforces the reverse — service stacks → RDS → cluster → VPC. **An exported output cannot be removed while another stack imports it.** Service stacks are independent of each other, so stage 1 deletes both in parallel.

### Stack rollback ≠ resource deletion
After `ROLLBACK_COMPLETE`, these resources can survive and block re-deploy:
- **ECR repos** (`DeletionPolicy: Retain`) — "repository already exists" on next create. Force-delete via `aws ecr delete-repository --force` if you want a clean slate.
- **Secrets Manager secrets** (7-day soft-delete window) — see above.
- **Failed stack itself** (`ROLLBACK_COMPLETE`) — cannot be updated, only deleted. Delete it before re-deploying.

### Two-role IAM model
- **`github-actions-deploy`** — assumed by the GitHub Actions runner via OIDC. Permissions: `cloudformation:*`, ECR push, `iam:PassRole` (scoped to the role below with `iam:PassedToService` condition), read-only `secretsmanager` and `ecs` for validation.
- **`cfn-deploy-role`** — assumed by *CloudFormation* during `aws cloudformation deploy --role-arn`. Holds the broad infra permissions (ECS, RDS, VPC, IAM, etc.). The runner can't directly create infra — it can only tell CFN to do so under this role. Limits blast radius of a compromised OIDC token.

`iam:PassRole` resource must be a specific ARN (no wildcards). The pattern is:
```json
{ "Effect": "Allow", "Action": "iam:PassRole",
  "Resource": "arn:aws:iam::ACCT:role/cfn-deploy-role",
  "Condition": { "StringEquals": { "iam:PassedToService": "cloudformation.amazonaws.com" } } }
```

## Docker on Alpine + Prisma

Multi-stage Dockerfile pattern in both services. Required because of Prisma's native engine binary:
1. **`builder` stage**: `apk add openssl` → `COPY prisma ./prisma` → `npm install` → `npx prisma generate` → `npm run build`
2. **`production` stage**: same `apk add openssl` and `COPY prisma` → `npm install --omit=dev` → **second `npx prisma generate`** (this one produces the alpine-musl engine binary) → `COPY --from=builder /app/dist ./dist`
3. **`chown -R appuser:appgroup /app` before `USER appuser`** — Prisma writes engine cache to `node_modules/@prisma/engines` on first connect; fails with EACCES if root owns the files.
4. **Container `CMD`**: `["sh", "-c", "node_modules/.bin/prisma migrate deploy && exec node dist/index.js"]` — migrations run before the app listens.

⚠ The schema's `output = "../generated/prisma-client"` produces files at `services/<svc>/generated/prisma-client`, NOT `node_modules/@prisma/client`. Imports in the service code must use the relative path.

## CI/CD workflow patterns

### Job-vs-step granularity
**"Re-run failed jobs" re-runs failed *jobs*, not failed *steps*.** Workflow steps inside the same job re-run as a unit. The `bootstrap.yml` deploy/validate split into two jobs is intentional: an IAM fix on the validate step doesn't force a 21-minute redeploy.

### When to add a new GitHub Actions secret/variable
- **Secret** (encrypted, fan-out): `AWS_ACCOUNT_ID`, any future API keys
- **Variable** (unencrypted, visible): region, environment name defaults
- **Workflow input** (per-run override): anything operators should be able to change at trigger time (region, env name, dry-run flags)

The `bootstrap.yml` and `teardown.yml` workflows use `workflow_dispatch.inputs` for everything operator-changeable. The OIDC role ARN is *constructed* from the `AWS_ACCOUNT_ID` secret, not stored separately.

### OIDC trust policy
Trust on `github-actions-deploy` is locked to `repo:Prixus/node-ecs:ref:refs/heads/main` with `StringEquals` (not `StringLike`). Means only workflows running on the `main` branch can assume the role. PRs and branches can't deploy — by design.

## Recurring lessons (the "we burned hours on this" list)

1. **Run the production Docker image locally before pushing.** Local `docker compose` uses `ts-node-dev` and skips the multi-stage build entirely — Dockerfile bugs only surface in CI. The cheapest possible safeguard against the most expensive type of failure.

2. **CFN circuit-breaker failures hide the real error in CloudWatch Logs.** The CFN event just says "deployment circuit breaker was triggered." Always pull `aws logs get-log-events` on the relevant log group before guessing at causes.

3. **`Re-run failed jobs` reuses the original commit SHA**, even if you've pushed new fixes to main. To get the latest code, trigger a *new* workflow run via the Run workflow button — not the re-run button.

4. **`Fn::ImportValue` is rigid by design**: you cannot remove an exported output while another stack imports it, even if you're updating both stacks in the same deploy. Always break importers first, then change the exporter.

5. **AWS marketing pushes the high-end products** (StackSets, Service Catalog, Control Tower). For a single-account/single-region setup, plain CFN stacks + a deploy script is right. Don't reach for power tools when the simple primitive works.

6. **Document with verification, not assertion.** "The Dockerfile has X" without checking that the Dockerfile actually has X writes aspirational docs that become wrong the moment someone edits the file. Read the file before describing it.
