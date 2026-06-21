# SAML 2.0 AWS Console Federation — Walkthrough

A step-by-step guide to letting people sign into the **AWS Management Console**
through your corporate identity provider (**AD FS** or **Microsoft Entra ID**),
with no IAM users and no AWS passwords. This is the flow in your diagram:

```
You (browser) → IdP portal → [authenticate against AD] → signed SAML assertion
        → POST to https://signin.aws.amazon.com/saml → STS issues temp creds
        → redirect → AWS Console (as an assumed IAM role)
```

**Contents**
1. [The mental model](#1-the-mental-model)
2. [Your diagram, annotated](#2-your-diagram-annotated)
3. [The AWS-side contract](#3-the-aws-side-contract)
4. [Deploy the AWS side with CDK](#4-deploy-the-aws-side-with-cdk)
5. [Configure AD FS](#5-configure-ad-fs)
6. [Configure Microsoft Entra ID](#6-configure-microsoft-entra-id)
7. [The metadata exchange & deploy order](#7-the-metadata-exchange--deploy-order)
8. [Test the sign-in](#8-test-the-sign-in)
9. [Security & real-world gotchas](#9-security--real-world-gotchas)

---

## 1. The mental model

**The problem.** You don't want to create an IAM user for every employee. Joiners,
leavers, and password resets already live in your corporate directory (Active
Directory / Entra ID). You want that directory to be the single source of truth
for *who* can reach AWS and *what* they can do.

**The solution — federation.** AWS trusts your IdP to vouch for users. When someone
needs the console, your IdP authenticates them and hands the browser a signed
**SAML assertion** — a short-lived XML document that says "this is alice@corp, and
she may assume these AWS roles." AWS verifies the signature, swaps the assertion
for **temporary** credentials via STS, and drops the user into the console.

**Three actors, three terms:**

| Term | In this setup | Role |
|---|---|---|
| **IdP** (Identity Provider) | AD FS / Entra ID | Authenticates the human, issues the signed assertion |
| **SP** (Service Provider) | AWS sign-in endpoint | Consumes the assertion, calls STS |
| **Assertion** | signed SAML XML | The "passport" — carries identity + which roles are allowed |

**The key idea to hold onto:** AWS never sees your users, groups, or passwords. The
*only* thing AWS knows is "I trust assertions signed by this certificate, and I
have some roles those assertions are allowed to request." **Who gets which role is
decided entirely on the IdP** by stamping a role ARN into the assertion. That
separation is the whole point of sections 5 and 6.

---

## 2. Your diagram, annotated

Each numbered arrow in the SAML flow maps to a concrete piece of configuration.
The right-hand column tells you *which part of this project makes that step work*.

| # | Diagram step | What actually happens | Configured by |
|---|---|---|---|
| 1 | User browses to IdP | Browser hits the IdP's sign-in page (AD FS `IdpInitiatedSignOn.aspx`, or Entra "My Apps") | IdP portal |
| 2 | IdP authenticates user | IdP checks the password against AD / the directory | IdP ↔ directory |
| 3 | IdP returns SAML assertion | IdP builds a **signed** XML assertion containing `NameID`, a **`Role`** attribute (which role ARNs the user may assume) and `RoleSessionName` | **IdP claim rules / app roles** (§5, §6) |
| 4 | Client POSTs assertion to AWS | Browser auto-submits a form to `https://signin.aws.amazon.com/saml` | The IdP's reply/ACS URL |
| 5 | AWS sign-in endpoint → STS | Endpoint calls **`sts:AssumeRoleWithSAML`**. STS **verifies the signature** using the cert it has on file, **checks the trust conditions**, and mints temporary credentials | **`iam.SamlProvider`** (the cert) + **role trust policy** (`SAML:aud`) — both in `lib/saml-federation-stack.ts` |
| 6 | Endpoint validates, sends redirect | Endpoint wraps the temp creds into a console URL and returns a 302 | AWS (nothing to configure) |
| 7 | Client is sent to the Console | Browser follows the redirect; user is in the console **as the assumed role** | The **IAM role** + its attached policy (§3) |

So the CDK in this repo is responsible for the boxes in steps **5 and 7**: the
identity-provider record (the certificate STS checks) and the roles (with their
trust + permissions). Steps **1–4** are the IdP's job — that's why we configure
AD FS / Entra ID separately.

---

## 3. The AWS-side contract

Everything AWS needs for federation is three things. Two are resources; one is a
set of attribute names the IdP must emit. Get these right and *any* SAML 2.0 IdP
works.

### 3.1 The IAM SAML identity provider

```
iam.SamlProvider  ←  your IdP's federation metadata XML
```

You upload the IdP's **federation metadata** — an XML document that contains the
IdP's issuer name and, critically, its **X.509 signing certificate**. STS uses
that certificate at step 5 to verify that the assertion really came from your IdP
and wasn't tampered with. No valid signature ⇒ no credentials.

> This certificate **expires**. When it rotates on the IdP, you must re-upload the
> metadata or every login breaks. This is the #1 operational gotcha — see §9.

### 3.2 The role trust policy

A federated role's trust policy (what CDK's `SamlConsolePrincipal` generates) says:

```json
{
  "Effect": "Allow",
  "Principal": { "Federated": "arn:aws:iam::<account>:saml-provider/<name>" },
  "Action": "sts:AssumeRoleWithSAML",
  "Condition": {
    "StringEquals": { "SAML:aud": "https://signin.aws.amazon.com/saml" }
  }
}
```

Read it as three clauses:
- **Principal** — "I trust assertions from *that* SAML provider."
- **Action** — `sts:AssumeRoleWithSAML` is the only API that consumes a SAML assertion.
- **`SAML:aud` condition** — "…but only if the assertion was addressed to the
  **console** sign-in endpoint." (`SAML:aud` matches the assertion's *Recipient*
  field. `https://signin.aws.amazon.com/saml` = browser console; a different value,
  `https://aws.amazon.com/SAML`, would be for CLI/programmatic federation.) This is
  exactly what `iam.SamlConsolePrincipal` sets for you.

### 3.3 The three "magic" SAML attributes

The assertion the IdP builds (step 3) must carry these attribute names *verbatim* —
they are an AWS contract, not arbitrary:

| Attribute name | Value | Required? |
|---|---|---|
| `https://aws.amazon.com/SAML/Attributes/Role` | `<roleArn>,<providerArn>` — one value **per role** the user may assume | ✅ Yes |
| `https://aws.amazon.com/SAML/Attributes/RoleSessionName` | A human label for the session (usually email/UPN). Shows up in CloudTrail and the console's top-right corner | ✅ Yes |
| `https://aws.amazon.com/SAML/Attributes/SessionDuration` | Session length in seconds (e.g. `14400`). Capped by the role's `maxSessionDuration` | ⬜ Optional |

The `Role` attribute is the linchpin. Its value is a **pair**: the role ARN *and*
the SAML provider ARN, comma-separated, e.g.:

```
arn:aws:iam::123456789012:role/production-saml-admin,arn:aws:iam::123456789012:saml-provider/production-idp
```

If a user belongs to several groups that each map to a role, the IdP emits the
`Role` attribute **multiple times**, and AWS shows a **role-picker** at sign-in.
This is why we build two roles — to make that mapping visible.

> The CDK stack outputs `AdminRoleAttributeValue` and `ReadOnlyRoleAttributeValue`
> as exactly these pre-assembled pairs, so you can paste them straight into the IdP.

---

## 4. Deploy the AWS side with CDK

### 4.1 The stack, in plain English

Open [`lib/saml-federation-stack.ts`](lib/saml-federation-stack.ts). It does three things:

```ts
// 1. Register the IdP and its signing certificate with IAM.
const provider = new iam.SamlProvider(this, 'IdpSamlProvider', {
  name: `${environmentName}-idp`,
  metadataDocument: iam.SamlMetadataDocument.fromFile(/* metadata/idp-metadata.xml */),
});

// 2a. A role for admins. SamlConsolePrincipal writes the trust policy from §3.2.
const adminRole = new iam.Role(this, 'SamlAdminRole', {
  roleName: `${environmentName}-saml-admin`,
  assumedBy: new iam.SamlConsolePrincipal(provider),     // ← Principal + Action + SAML:aud
  managedPolicies: [iam.ManagedPolicy.fromAwsManagedPolicyName('AdministratorAccess')],
  maxSessionDuration: cdk.Duration.hours(4),
});

// 2b. A read-only role with identical trust.
const readOnlyRole = new iam.Role(this, 'SamlReadOnlyRole', { /* ReadOnlyAccess */ });

// 3. Output the provider ARN and the ready-to-paste "Role attribute" pairs.
new cdk.CfnOutput(this, 'AdminRoleAttributeValue', {
  value: `${adminRole.roleArn},${provider.samlProviderArn}`,
});
```

Two design notes worth understanding:

- **`SamlConsolePrincipal` vs `SamlPrincipal`.** Both create the federated trust,
  but `SamlConsolePrincipal` adds the `SAML:aud = https://signin.aws.amazon.com/saml`
  condition automatically — scoping the role to console sign-in. Using the wrong one
  is a classic "it should work but the assertion is rejected" bug.

- **`maxSessionDuration`.** The effective console session is
  `min(maxSessionDuration, SessionDuration attribute from the IdP)`. The default cap
  is **one hour**; we raise it to four so admins aren't bounced mid-task.

### 4.2 Render it (no AWS account needed)

```bash
cd infra/saml-cdk
npm install
npx cdk synth
```

`cdk synth` reads `metadata/idp-metadata.sample.xml` by default and prints the
CloudFormation it would deploy. Great for reading; it touches nothing.

### 4.3 Deploy to a sandbox account

```bash
# Provide your REAL IdP metadata first (how to get it: §5.1 / §6.5):
#   → save it as infra/saml-cdk/metadata/idp-metadata.xml

npx cdk bootstrap                                       # one-time per account/region
npx cdk deploy -c metadataPath=metadata/idp-metadata.xml
```

On success CDK prints the outputs:

```
production-saml-federation.SamlProviderArn          = arn:aws:iam::123456789012:saml-provider/production-idp
production-saml-federation.AdminRoleAttributeValue  = arn:aws:iam::123456789012:role/production-saml-admin,arn:aws:iam::123456789012:saml-provider/production-idp
production-saml-federation.ReadOnlyRoleAttributeValue = arn:aws:iam::123456789012:role/production-saml-readonly,arn:aws:iam::123456789012:saml-provider/production-idp
```

**Keep these.** You paste the `*AttributeValue` strings into the IdP next.

---

## 5. Configure AD FS

You configure two things in AD FS: a **relying party trust** for AWS (so AD FS
knows where to send assertions and how to format them) and **claim rules** (so the
assertion carries the magic attributes from §3.3).

### 5.1 Get the metadata flowing both ways

- **AWS needs AD FS's metadata** (for §4.3). Export it from:
  `https://<adfs-host>/FederationMetadata/2007-06/FederationMetadata.xml`
  Save it as `metadata/idp-metadata.xml` and deploy.

- **AD FS needs AWS's metadata.** AWS publishes a fixed SP metadata document at:
  `https://signin.aws.amazon.com/static/saml-metadata.xml`
  You'll point the relying party trust at that URL.

### 5.2 Add the relying party trust

In **AD FS Management → Relying Party Trusts → Add Relying Party Trust**:

1. **Claims aware** → Start.
2. **Import data about the relying party published online or on a local network**,
   and enter the federation metadata URL:
   `https://signin.aws.amazon.com/static/saml-metadata.xml`
3. Display name: `Amazon Web Services`.
4. Access control policy: `Permit everyone` (or restrict to a group — a good idea).
5. Finish, leaving **Configure claims issuance policy for this application** ticked.

This imports AWS's entity ID (`urn:amazon:webservices`) and the assertion consumer
URL (`https://signin.aws.amazon.com/saml`) for you.

### 5.3 Add the four claim rules

Open the trust's **Edit Claim Issuance Policy** and add these rules **in order**.
This is the canonical AWS rule set.

**Rule 1 — Name ID** (template: *Transform an Incoming Claim*)
- Incoming claim type: `Windows account name`
- Outgoing claim type: `Name ID`
- Outgoing name ID format: `Persistent Identifier`
- Pass through all claim values.

**Rule 2 — RoleSessionName** (template: *Send LDAP Attributes as Claims*)
- Attribute store: `Active Directory`
- LDAP attribute `E-Mail-Addresses` → Outgoing claim type:
  `https://aws.amazon.com/SAML/Attributes/RoleSessionName`

**Rule 3 — Get AD Groups** (template: *Send Claims Using a Custom Rule*)

```
c:[Type == "http://schemas.microsoft.com/ws/2008/06/identity/claims/windowsaccountname", Issuer == "AD AUTHORITY"]
 => add(store = "Active Directory", types = ("http://temp/variable"), query = ";tokenGroups;{0}", param = c.Value);
```

This pulls the user's AD group names into a temporary claim.

**Rule 4 — Roles** (template: *Send Claims Using a Custom Rule*)

```
c:[Type == "http://temp/variable", Value =~ "(?i)^AWS-"]
 => issue(Type = "https://aws.amazon.com/SAML/Attributes/Role",
          Value = RegExReplace(c.Value, "AWS-",
            "arn:aws:iam::123456789012:saml-provider/production-idp,arn:aws:iam::123456789012:role/"));
```

(Replace the account ID and provider name with your `SamlProviderArn` output.)

### 5.4 How the naming convention links a group to a role

Rule 4 is elegant once you see it. It takes any AD group beginning with `AWS-` and
rewrites the `AWS-` prefix into the provider-ARN + role-ARN prefix. So:

| AD group | becomes Role attribute value | user can assume |
|---|---|---|
| `AWS-production-saml-admin` | `…:role/production-saml-admin,…:saml-provider/production-idp` | the Admin role |
| `AWS-production-saml-readonly` | `…:role/production-saml-readonly,…:saml-provider/production-idp` | the ReadOnly role |

**So the rule is: create an AD group named `AWS-<roleName>` and add users to it.**
Group membership *is* the role mapping. A user in both groups gets a role-picker.
No AD group ⇒ no `Role` attribute ⇒ AWS rejects the sign-in (by design).

---

## 6. Configure Microsoft Entra ID

Entra ID reaches the same destination — an assertion carrying the three magic
attributes — through a portal UI instead of claim-rule script.

### 6.1 Add the gallery application

**Entra admin center → Enterprise applications → New application →** search
**"AWS Single-Account Access"** → **Create**. (This gallery app is preconfigured
by Microsoft for IAM SAML federation to a single AWS account. Don't confuse it with
"AWS IAM Identity Center", which is for AWS's own SSO service.)

### 6.2 Turn on SAML SSO

In the app: **Single sign-on → SAML**. The **Basic SAML Configuration**
(Identifier and Reply URL pointing at `signin.aws.amazon.com/saml`) is **pre-filled
by the gallery app** — you normally leave it as-is.

### 6.3 Set the attributes & claims

Under **Attributes & Claims**, ensure these exist:

| Claim name | Source |
|---|---|
| `https://aws.amazon.com/SAML/Attributes/RoleSessionName` | `user.userprincipalname` (or `user.mail`) |
| `https://aws.amazon.com/SAML/Attributes/Role` | `user.assignedroles` |
| `https://aws.amazon.com/SAML/Attributes/SessionDuration` *(optional)* | a constant, e.g. `14400` |

### 6.4 Get the role ARNs into Entra — two ways

The `Role` claim above pulls from `user.assignedroles`, so Entra needs to *know*
your AWS role-ARN pairs. Pick one approach:

- **A. Automatic provisioning (recommended for real use).** On the app's
  **Provisioning** tab, supply the access key of an IAM user that has
  `iam:ListRoles` (Microsoft documents the exact policy). Entra periodically imports
  every role in the account and exposes them in the role dropdown under
  **Users and groups**. You then just assign people/groups to a role — no ARN
  typing.

- **B. Manual app roles (good for understanding the mechanism).** Edit the app's
  **manifest** and add entries to `appRoles`, where each role's `value` is the exact
  pair from your CDK outputs:

  ```json
  {
    "displayName": "AWS Admin",
    "value": "arn:aws:iam::123456789012:role/production-saml-admin,arn:aws:iam::123456789012:saml-provider/production-idp",
    "allowedMemberTypes": ["User"],
    "id": "<generate-a-guid>",
    "isEnabled": true
  }
  ```

  Then assign users to that app role under **Users and groups**. Whatever role a
  user is assigned becomes their `Role` attribute value.

### 6.5 Download the federation metadata for AWS

Back on **Single sign-on → SAML**, in the **SAML Certificates** card, download
**Federation Metadata XML**. Save it as `metadata/idp-metadata.xml` and deploy the
CDK stack (§4.3). That file carries Entra's signing certificate — the thing AWS
verifies assertions against.

### 6.6 Assign users

Under **Users and groups**, assign the people (or groups, with B/automatic
provisioning) who should reach AWS, and which role each gets. Same outcome as the
AD FS groups: assignment here decides the `Role` attribute, which decides the role.

---

## 7. The metadata exchange & deploy order

There's a chicken-and-egg between the two sides — each needs an identifier from the
other. Resolve it in this order:

```
┌─ 1. IdP ──────────────┐        ┌─ 2. AWS (this CDK) ───────────┐
│ Export IdP federation │  ───▶  │ cdk deploy with that metadata │
│ metadata (cert + URLs)│        │ → creates SAML provider + roles│
└───────────────────────┘        │ → outputs role/provider ARNs   │
                                  └───────────────┬───────────────┘
                                                  │ ARNs
                                                  ▼
                                  ┌─ 3. IdP again ────────────────┐
                                  │ Relying party trust uses AWS's │
                                  │ fixed SP metadata, and claim   │
                                  │ rules / app roles emit the ARNs│
                                  └───────────────────────────────┘
```

1. **IdP → AWS:** export the IdP metadata, save as `metadata/idp-metadata.xml`.
2. **AWS:** `cdk deploy` → note the `SamlProviderArn` and `*RoleAttributeValue` outputs.
3. **IdP:** create the AWS relying party trust (it pulls AWS's *fixed* SP metadata at
   `https://signin.aws.amazon.com/static/saml-metadata.xml`), then put the ARNs from
   step 2 into the `Role` mapping (AD FS Rule 4, or Entra app roles/provisioning).

Note the asymmetry: **AWS's** SP metadata never changes (it's a public, static URL),
but **your IdP's** metadata changes whenever its signing certificate rotates — which
is why step 1 recurs over the system's lifetime (see §9).

---

## 8. Test the sign-in

SAML console federation is **IdP-initiated** — the user always starts at the IdP,
never at AWS.

- **AD FS:** browse to `https://<adfs-host>/adfs/ls/IdpInitiatedSignOn.aspx` and pick
  **Amazon Web Services**. (Newer AD FS hides this page by default; enable it with
  `Set-AdfsProperties -EnableIdPInitiatedSignonPage $true`.)
- **Entra ID:** go to `https://myapps.microsoft.com` and click the **AWS
  Single-Account Access** tile.

Either way the browser POSTs the assertion to `https://signin.aws.amazon.com/saml`.
Then:

- **One role** → you land directly in the console as that role.
- **Multiple roles** → AWS shows a **role-selection page**; choose one.

Confirm success in the console's top-right: it reads
`<RoleSessionName> @ <account>` and the role name. In CloudTrail you'll find an
`AssumeRoleWithSAML` event, and your identity appears as
`arn:aws:sts::<account>:assumed-role/<role>/<RoleSessionName>`.

---

## 9. Security & real-world gotchas

**🔴 Certificate rotation — the #1 cause of "federation suddenly broke."**
The IdP's token-signing certificate is embedded in the metadata you uploaded. When
it rotates (AD FS auto-rolls it **annually** by default via AutoCertificateRollover;
Entra certs expire too), AWS still has the *old* cert and rejects every new
assertion. **Mitigation:** track the expiry, and re-export + redeploy the metadata
*before* it lapses. Treat the metadata as something that needs periodic refresh, not
a one-time upload.

**`SAML:aud` must match the endpoint.** Console roles must use
`https://signin.aws.amazon.com/saml` (what `SamlConsolePrincipal` sets). A mismatch
produces an opaque "your request included an invalid SAML response" error.

**Clock skew.** Assertions carry `NotBefore` / `NotOnOrAfter` (typically a 5-minute
window). If the IdP's clock drifts, valid assertions are rejected as expired or
not-yet-valid. Keep the IdP NTP-synced.

**Session duration is a `min()`.** Effective session =
`min(role maxSessionDuration, SessionDuration attribute)`. If sessions feel too
short, raise *both*. The role default cap is only 1 hour.

**Least privilege.** This demo attaches `AdministratorAccess`. In production, attach
scoped policies and consider a **permissions boundary** on federated roles so a
mistaken policy can't escalate. The role's *permissions* are independent of the
*trust* — federation controls who gets in, the policy controls what they can do.

**Control is at the IdP.** Any user the IdP vouches for, with a valid `Role`
attribute, can assume that role. Your real access control therefore lives in **group
membership** (AD FS) / **app assignment** (Entra) and in *which* role ARNs the IdP is
allowed to emit. Audit those, not just the AWS side.

**Auditing.** Every federated login is an `AssumeRoleWithSAML` event in CloudTrail,
and the `RoleSessionName` you chose (email/UPN) is what shows up as the actor — so
pick something that identifies a real person.

**One provider, many roles.** You need only one `iam.SamlProvider` per IdP; every
federated role references it. Adding a third role later is just another `iam.Role`
with the same `SamlConsolePrincipal` — no new provider, no IdP metadata change.
