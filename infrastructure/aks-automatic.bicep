@description('Azure region for AKS Automatic cluster.')
param location string = resourceGroup().location

@description('Cluster name.')
param clusterName string

@description('API server delegated subnet ID.')
param apiServerSubnetId string

@description('Managed system node pool subnet ID.')
param systemNodeSubnetId string

@description('NAP user worker node subnet ID.')
param userNodeSubnetId string

@description('User-assigned managed identity resource ID with Network Contributor on the VNet.')
param uamiId string

@description('ACR name for AcrPull role assignment to kubelet identity.')
param acrName string

@description('Optional Microsoft Entra principal object ID to grant AKS RBAC Cluster Admin.')
param adminPrincipalId string = ''

@description('Principal type for adminPrincipalId.')
@allowed([
  'User'
  'Group'
  'ServicePrincipal'
])
param adminPrincipalType string = 'User'

@description('Optional Log Analytics workspace ID when monitoring is enabled.')
param logAnalyticsWorkspaceId string = ''

@description('Tags applied to resources.')
param tags object = {}

var acrPullRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
var aksRbacClusterAdminRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b')
var aksClusterUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4abbcc35-e782-43d8-92c5-2d3f1bd2253f')

resource existingAcr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: acrName
}

resource aks 'Microsoft.ContainerService/managedClusters@2026-06-02-preview' = {
  name: clusterName
  location: location
  tags: tags
  sku: {
    name: 'Automatic'
    tier: 'Standard'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${uamiId}': {}
    }
  }
  properties: {
    apiServerAccessProfile: {
      subnetId: apiServerSubnetId
    }
    networkProfile: {
      outboundType: 'loadBalancer'
    }
    hostedSystemProfile: {
      enabled: true
      systemNodeSubnetID: systemNodeSubnetId
      nodeSubnetID: userNodeSubnetId
    }
    ingressProfile: {
      webAppRouting: {
        enabled: true
      }
    }
    addonProfiles: !empty(logAnalyticsWorkspaceId) ? {
      omsagent: {
        enabled: true
        config: {
          logAnalyticsWorkspaceResourceID: logAnalyticsWorkspaceId
        }
      }
    } : {}
  }
}

resource kubeletAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(existingAcr.id, aks.id, acrPullRoleId)
  scope: existingAcr
  properties: {
    roleDefinitionId: acrPullRoleId
    principalId: aks.properties.identityProfile.kubeletidentity.objectId
    principalType: 'ServicePrincipal'
  }
}

resource adminRbacRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(adminPrincipalId)) {
  name: guid(aks.id, adminPrincipalId, aksRbacClusterAdminRoleId)
  scope: aks
  properties: {
    roleDefinitionId: aksRbacClusterAdminRoleId
    principalId: adminPrincipalId
    principalType: adminPrincipalType
  }
}

resource adminClusterUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(adminPrincipalId)) {
  name: guid(aks.id, adminPrincipalId, aksClusterUserRoleId)
  scope: aks
  properties: {
    roleDefinitionId: aksClusterUserRoleId
    principalId: adminPrincipalId
    principalType: adminPrincipalType
  }
}

output clusterId string = aks.id
output clusterName string = aks.name
output clusterFqdn string = aks.properties.fqdn
output skuName string = aks.sku.name
output kubeletObjectId string = aks.properties.identityProfile.kubeletidentity.objectId

