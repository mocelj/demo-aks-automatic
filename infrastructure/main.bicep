@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Base prefix for demo resources.')
@minLength(3)
@maxLength(16)
param namePrefix string = 'railaksdemo'

@description('Optional Microsoft Entra object ID granted AKS RBAC Cluster Admin.')
param adminPrincipalId string = ''

@description('Principal type for adminPrincipalId.')
@allowed([
  'User'
  'Group'
  'ServicePrincipal'
])
param adminPrincipalType string = 'User'

@description('Deploy Phase 3 persistence services (private PostgreSQL + Azure Files).')
param enableDataServices bool = false

@description('Database administrator username when enableDataServices is true.')
param dbAdminUsername string = 'raildemoadmin'

@description('Database administrator password when enableDataServices is true.')
@secure()
param dbAdminPassword string = ''

@description('Deploy optional Log Analytics workspace + Container Insights.')
param enableMonitoring bool = false

@description('ACR SKU.')
@allowed([
  'Basic'
  'Standard'
  'Premium'
])
param acrSku string = 'Basic'

@description('Resource tags.')
param tags object = {
  project: 'aks-automatic-resilience-demo'
  industry: 'rail'
  environment: 'demo'
}

var uniqueSuffix = substring(uniqueString(subscription().subscriptionId, resourceGroup().id, namePrefix), 0, 6)
var cleanPrefix = toLower(replace(namePrefix, '-', ''))
var acrName = take('${cleanPrefix}acr${uniqueSuffix}', 50)
var storageAccountName = take('${cleanPrefix}nfs${uniqueSuffix}', 24)
var clusterName = '${namePrefix}-aks'
var pgServerName = '${namePrefix}-pg-${uniqueSuffix}'
var logWorkspaceName = '${namePrefix}-law-${uniqueSuffix}'
var monitorWorkspaceName = '${namePrefix}-amw-${uniqueSuffix}'
var grafanaName = take('${cleanPrefix}-gf-${uniqueSuffix}', 23)

module network './network.bicep' = {
  name: 'deploy-network'
  params: {
    location: location
    namePrefix: namePrefix
    tags: tags
  }
}

module acr './acr.bicep' = {
  name: 'deploy-acr'
  params: {
    location: location
    acrName: acrName
    acrSku: acrSku
    tags: tags
  }
}

module aks './aks-automatic.bicep' = {
  name: 'deploy-aks-automatic'
  params: {
    location: location
    clusterName: clusterName
    apiServerSubnetId: network.outputs.apiServerSubnetId
    systemNodeSubnetId: network.outputs.systemNodeSubnetId
    userNodeSubnetId: network.outputs.userNodeSubnetId
    uamiId: network.outputs.uamiId
    acrName: acr.outputs.acrName
    adminPrincipalId: adminPrincipalId
    adminPrincipalType: adminPrincipalType
    tags: tags
  }
}

module monitoring './monitoring.bicep' = if (enableMonitoring) {
  name: 'deploy-monitoring'
  params: {
    location: location
    workspaceName: logWorkspaceName
    monitorWorkspaceName: monitorWorkspaceName
    grafanaName: grafanaName
    clusterName: clusterName
    clusterResourceId: aks.outputs.clusterId
    kubeletObjectId: aks.outputs.kubeletObjectId
    adminPrincipalId: adminPrincipalId
    adminPrincipalType: adminPrincipalType
    tags: tags
  }
}

module postgresql './postgresql.bicep' = if (enableDataServices) {
  name: 'deploy-postgresql'
  params: {
    location: location
    serverName: pgServerName
    vnetId: network.outputs.vnetId
    postgresSubnetId: network.outputs.postgresSubnetId
    administratorLogin: dbAdminUsername
    administratorLoginPassword: dbAdminPassword
    tags: tags
  }
}

module storage './storage.bicep' = if (enableDataServices) {
  name: 'deploy-storage'
  params: {
    location: location
    storageAccountName: storageAccountName
    vnetId: network.outputs.vnetId
    privateEndpointSubnetId: network.outputs.privateEndpointSubnetId
    tags: tags
  }
}

output clusterName string = aks.outputs.clusterName
output clusterFqdn string = aks.outputs.clusterFqdn
output clusterSkuName string = aks.outputs.skuName
output acrName string = acr.outputs.acrName
output acrLoginServer string = acr.outputs.acrLoginServer
output vnetName string = network.outputs.vnetName
output postgresServerFqdn string = enableDataServices ? postgresql!.outputs.serverFqdn : ''
output postgresDatabaseName string = enableDataServices ? postgresql!.outputs.databaseName : ''
output storageAccountName string = enableDataServices ? storage!.outputs.storageAccountName : ''
output storageShareName string = enableDataServices ? storage!.outputs.shareName : ''
output logAnalyticsWorkspaceId string = enableMonitoring ? monitoring!.outputs.workspaceId : ''
output monitorWorkspaceId string = enableMonitoring ? monitoring!.outputs.monitorWorkspaceId : ''
output prometheusIngestionUrl string = enableMonitoring ? monitoring!.outputs.prometheusIngestionUrl : ''
output grafanaId string = enableMonitoring ? monitoring!.outputs.grafanaId : ''
output grafanaEndpoint string = enableMonitoring ? monitoring!.outputs.grafanaEndpoint : ''

