#!/usr/bin/env node
import * as cdk from 'aws-cdk-lib';
import { SamlFederationStack } from '../lib/saml-federation-stack';

const app = new cdk.App();

// Environment name prefixes the role names (e.g. "production-saml-admin") so the
// same stack can be deployed into staging/prod without name collisions.
//   Override: cdk deploy -c environmentName=staging
const environmentName: string = app.node.tryGetContext('environmentName') ?? 'production';

// Path to the IdP's federation metadata XML, relative to this CDK app's root.
// Defaults to the committed SAMPLE so `cdk synth` works out of the box for reading.
// For a real deploy, export your IdP's metadata to metadata/idp-metadata.xml and run:
//   cdk deploy -c metadataPath=metadata/idp-metadata.xml
const metadataPath: string =
  app.node.tryGetContext('metadataPath') ?? 'metadata/idp-metadata.sample.xml';

new SamlFederationStack(app, `${environmentName}-saml-federation`, {
  environmentName,
  metadataPath,
  // IAM is global, but a SAML provider is still created in a specific account.
  // These come from your AWS CLI profile / environment at deploy time.
  env: {
    account: process.env.CDK_DEFAULT_ACCOUNT,
    region: process.env.CDK_DEFAULT_REGION,
  },
  description: 'SAML 2.0 AWS Console federation: IAM SAML provider + Admin/ReadOnly roles',
});
