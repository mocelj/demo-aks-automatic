@description('Azure region for PostgreSQL Flexible Server.')
param location string = resourceGroup().location

@description('PostgreSQL Flexible Server name.')
param serverName string

@description('VNet resource ID to link Private DNS zone.')
param vnetId string

@description('Delegated PostgreSQL subnet resource ID.')
param postgresSubnetId string

@description('Database administrator username.')
param administratorLogin string = 'raildemoadmin'

@description('Database administrator password.')
@secure()
param administratorLoginPassword string

@description('Application database name.')
param databaseName string = 'raildemo'

@description('PostgreSQL SKU name.')
param skuName string = 'Standard_D2s_v3'

@description('PostgreSQL SKU tier.')
@allowed([
  'Burstable'
  'GeneralPurpose'
  'MemoryOptimized'
])
param skuTier string = 'GeneralPurpose'

@description('High availability mode (ZoneRedundant requires GeneralPurpose or MemoryOptimized tier).')
@allowed([
  'Disabled'
  'SameZone'
  'ZoneRedundant'
])
param haMode string = 'ZoneRedundant'

@description('Storage size in GiB.')
param storageSizeGB int = 32

@description('PostgreSQL major version.')
param postgresVersion string = '16'

@description('Tags applied to resources.')
param tags object = {}

var privateDnsZoneName = '${serverName}.private.postgres.database.azure.com'

resource privateDnsZone 'Microsoft.Network/privateDnsZones@2020-06-01' = {
  name: privateDnsZoneName
  location: 'global'
  tags: tags
}

resource vnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = {
  parent: privateDnsZone
  name: '${serverName}-vnet-link'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnetId
    }
  }
}

resource pgServer 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: serverName
  location: location
  tags: tags
  sku: {
    name: skuName
    tier: skuTier
  }
  properties: {
    version: postgresVersion
    administratorLogin: administratorLogin
    administratorLoginPassword: administratorLoginPassword
    storage: {
      storageSizeGB: storageSizeGB
    }
    backup: {
      backupRetentionDays: 7
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: haMode
    }
    network: {
      delegatedSubnetResourceId: postgresSubnetId
      privateDnsZoneArmResourceId: privateDnsZone.id
    }
  }
  dependsOn: [
    vnetLink
  ]
}

resource appDb 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: pgServer
  name: databaseName
  properties: {
    charset: 'UTF8'
    collation: 'en_US.utf8'
  }
}

output serverFqdn string = pgServer.properties.fullyQualifiedDomainName
output serverName string = pgServer.name
output databaseName string = appDb.name

