targetScope = 'resourceGroup'

@description('GitHub owner/repository, matching the repository that runs the workflow.')
param githubRepository string

@description('Protected GitHub environment used by the rule deployment job.')
param githubEnvironment string = 'production'

@description('Exact GitHub OIDC subject. Override the name-based default for repositories using immutable subjects.')
@minLength(1)
param githubSubject string = 'repo:${githubRepository}:environment:${githubEnvironment}'

param identityName string = 'defender-rules-deployer'
param location string = resourceGroup().location

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: identityName
  location: location
}

resource federation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: identity
  name: 'github-environment'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    subject: githubSubject
    audiences: ['api://AzureADTokenExchange']
  }
}

output clientId string = identity.properties.clientId
output principalId string = identity.properties.principalId
output tenantId string = identity.properties.tenantId
