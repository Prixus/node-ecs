# SAML 2.0 AWS Console Federation (CDK)

A small, self-contained AWS CDK app that builds the **AWS side** of SAML 2.0
federation for the AWS Management Console — the flow in the diagram where a user
logs into a corporate IdP (AD FS / Microsoft Entra ID) and lands in the AWS
Console without an IAM user or password.

> This package is intentionally **isolated** from the rest of the repo. The
> production infrastructure under `infra/*.yml` is CloudFormation; this is a
> separate CDK app for learning the SAML setup. It is not wired into
> `deploy.sh`, the npm workspaces, or any pipeline. Read it, `cdk synth` it,
> deploy it to a sandbox account if you like — it touches nothing else.

## Read this first

📖 **[WALKTHROUGH.md](WALKTHROUGH.md)** — the full step-by-step: the mental model,
your diagram annotated, the AWS-side contract, deploying with CDK, configuring
**AD FS** and **Microsoft Entra ID**, testing the sign-in, and the real-world
gotchas (certificate rotation, session duration, `SAML:aud`).

## What it creates

| Resource | Purpose |
|---|---|
| `iam.SamlProvider` | Stores the IdP's signing certificate so STS can verify assertions |
| `iam.Role` **Admin** | `AdministratorAccess`, trusts the SAML provider for console sign-in |
| `iam.Role` **ReadOnly** | `ReadOnlyAccess`, same trust |
| `CfnOutput` × 5 | The provider ARN and the ready-to-paste `Role` attribute values for your IdP |

## File map

```
infra/saml-cdk/
├── README.md                      ← you are here
├── WALKTHROUGH.md                 ← the main guide (start here)
├── bin/saml-federation.ts         ← CDK app entry point (reads context, instantiates the stack)
├── lib/saml-federation-stack.ts   ← the stack: SAML provider + 2 roles + outputs
├── metadata/
│   └── idp-metadata.sample.xml    ← placeholder IdP metadata (replace for a real deploy)
├── cdk.json                       ← CDK app config
├── package.json                   ← aws-cdk-lib dependency
└── tsconfig.json
```

## Prerequisites

- Node.js 18+ and npm
- AWS credentials for a **sandbox** account (`aws configure` / `AWS_PROFILE`)
- AWS CDK Toolkit: `npm install -g aws-cdk` (or use the local `npx cdk`)

## Quick start (read-only)

```bash
cd infra/saml-cdk
npm install
npx cdk synth          # renders the CloudFormation — works with the sample metadata
```

## Deploy to a sandbox account

```bash
# 1. Drop your real IdP metadata here (see WALKTHROUGH.md §4):
#    metadata/idp-metadata.xml

# 2. One-time per account/region:
npx cdk bootstrap

# 3. Deploy, pointing at the real metadata file:
npx cdk deploy -c metadataPath=metadata/idp-metadata.xml

# 4. Copy the AdminRoleAttributeValue / ReadOnlyRoleAttributeValue outputs
#    into your IdP's Role-attribute configuration (WALKTHROUGH.md §5 / §6).

# Tear down when done:
npx cdk destroy
```

Override the environment prefix with `-c environmentName=staging` (default
`production`), which changes the role names to e.g. `staging-saml-admin`.
