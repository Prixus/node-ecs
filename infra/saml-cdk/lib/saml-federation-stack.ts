import * as path from 'path';
import * as cdk from 'aws-cdk-lib';
import { Construct } from 'constructs';
import * as iam from 'aws-cdk-lib/aws-iam';

export interface SamlFederationStackProps extends cdk.StackProps {
  /** Prefixes resource names so multiple environments can coexist (e.g. "production"). */
  readonly environmentName: string;
  /** Path (relative to the CDK app root) to the IdP's federation metadata XML. */
  readonly metadataPath: string;
}

/**
 * The AWS half of SAML 2.0 console federation.
 *
 * It creates exactly two kinds of resource:
 *
 *   1. An IAM SAML *identity provider* — a record of your external IdP that stores
 *      its X.509 signing certificate. STS uses that certificate to verify the
 *      signature on every incoming SAML assertion.
 *
 *   2. IAM *roles* that federated users assume. Their trust policy says, in effect:
 *      "allow sts:AssumeRoleWithSAML from <this provider>, but only when the
 *       assertion's audience is the AWS Console sign-in endpoint."
 *
 * What this stack does NOT do — and cannot do — is decide *which user* gets
 * *which role*. That is the IdP's job: it stamps a role's ARN into the assertion's
 * `Role` attribute based on the user's group membership. The role ARNs this stack
 * outputs are the exact strings you wire into the IdP. See WALKTHROUGH.md.
 */
export class SamlFederationStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props: SamlFederationStackProps) {
    super(scope, id, props);

    const { environmentName, metadataPath } = props;

    // ---- 1. The IAM SAML identity provider ------------------------------------
    // `SamlMetadataDocument.fromFile` reads the XML at synth time and embeds it in
    // the CloudFormation template. The document carries the IdP's entityID (issuer)
    // and its signing certificate.
    //
    // ⚠️  Certificate rotation: when the IdP's token-signing certificate rolls over
    //     (AD FS does this annually by default), re-export the metadata and redeploy.
    //     If you don't, STS can no longer verify assertions and EVERY login fails.
    const provider = new iam.SamlProvider(this, 'IdpSamlProvider', {
      name: `${environmentName}-idp`,
      metadataDocument: iam.SamlMetadataDocument.fromFile(
        path.join(__dirname, '..', metadataPath),
      ),
    });

    // ---- 2a. Admin role -------------------------------------------------------
    // `SamlConsolePrincipal` writes the trust policy for us:
    //     Principal: { "Federated": "<provider ARN>" }
    //     Action:    "sts:AssumeRoleWithSAML"
    //     Condition: { "StringEquals": { "SAML:aud": "https://signin.aws.amazon.com/saml" } }
    //
    // That SAML:aud condition is the whole reason these roles are "console" roles:
    // it requires the assertion to be addressed to the browser sign-in endpoint.
    const adminRole = new iam.Role(this, 'SamlAdminRole', {
      roleName: `${environmentName}-saml-admin`,
      description: 'Assumed via SAML by members of the AWS-Admin IdP group',
      assumedBy: new iam.SamlConsolePrincipal(provider),
      managedPolicies: [
        // Demo grant. In production, attach a least-privilege policy instead.
        iam.ManagedPolicy.fromAwsManagedPolicyName('AdministratorAccess'),
      ],
      // The effective session length is min(maxSessionDuration, the SessionDuration
      // attribute the IdP sends). The default cap is only 1 hour — raise it so
      // federated admins aren't logged out mid-task.
      maxSessionDuration: cdk.Duration.hours(4),
    });

    // ---- 2b. Read-only role ---------------------------------------------------
    // Identical trust, narrower permissions. Two roles is all it takes to make the
    // group-to-role mapping concrete: the IdP decides which ARN lands in the
    // assertion, and therefore which of these the user can pick at sign-in.
    const readOnlyRole = new iam.Role(this, 'SamlReadOnlyRole', {
      roleName: `${environmentName}-saml-readonly`,
      description: 'Assumed via SAML by members of the AWS-ReadOnly IdP group',
      assumedBy: new iam.SamlConsolePrincipal(provider),
      managedPolicies: [
        iam.ManagedPolicy.fromAwsManagedPolicyName('ReadOnlyAccess'),
      ],
      maxSessionDuration: cdk.Duration.hours(4),
    });

    // ---- 3. Outputs -----------------------------------------------------------
    // The IdP's `Role` attribute value is a PAIR: "<roleArn>,<providerArn>".
    // These outputs hand you those exact strings to paste into AD FS claim rules
    // or Entra ID app roles — no manual ARN assembly, no typos.
    new cdk.CfnOutput(this, 'SamlProviderArn', {
      value: provider.samlProviderArn,
      description: 'ARN of the IAM SAML provider (the second half of every Role attribute value)',
    });

    new cdk.CfnOutput(this, 'AdminRoleArn', {
      value: adminRole.roleArn,
      description: 'Admin role ARN',
    });
    new cdk.CfnOutput(this, 'AdminRoleAttributeValue', {
      value: `${adminRole.roleArn},${provider.samlProviderArn}`,
      description: 'Full SAML Role attribute value to emit for AWS-Admin group members',
    });

    new cdk.CfnOutput(this, 'ReadOnlyRoleArn', {
      value: readOnlyRole.roleArn,
      description: 'ReadOnly role ARN',
    });
    new cdk.CfnOutput(this, 'ReadOnlyRoleAttributeValue', {
      value: `${readOnlyRole.roleArn},${provider.samlProviderArn}`,
      description: 'Full SAML Role attribute value to emit for AWS-ReadOnly group members',
    });
  }
}
