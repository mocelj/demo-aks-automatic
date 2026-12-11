@description('Azure region for Log Analytics Workspace.')
param location string = resourceGroup().location

@description('Workspace name.')
param workspaceName string

@description('Retention in days.')
param retentionInDays int = 30

@description('Tags applied to resources.')
param tags object = {}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: workspaceName
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: retentionInDays
  }
}

output workspaceId string = workspace.id
output workspaceName string = workspace.name

