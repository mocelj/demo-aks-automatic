@description('Azure region for network resources.')
param location string = resourceGroup().location

@description('Name prefix for network resources.')
param namePrefix string

@description('Tags applied to resources.')
param tags object = {}

@description('VNet CIDR.')
param vnetAddressPrefix string = '172.19.0.0/16'

var vnetName = '${namePrefix}-vnet'
var uamiName = '${namePrefix}-aks-uami'
var networkContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4d97b98b-1d4f-4787-a291-c67834d212e7')

resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: uamiName
  location: location
  tags: tags
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: [
      {
        name: 'apiServerSubnet'
        properties: {
          addressPrefix: '172.19.0.0/28'
          delegations: [
            {
              name: 'aks-apiserver-delegation'
              properties: {
                serviceName: 'Microsoft.ContainerService/managedClusters'
              }
            }
          ]
        }
      }
      {
        name: 'systemNodeSubnet'
        properties: {
          addressPrefix: '172.19.0.64/26'
        }
      }
      {
        name: 'userNodeSubnet'
        properties: {
          addressPrefix: '172.19.1.0/24'
        }
      }
      {
        name: 'postgresSubnet'
        properties: {
          addressPrefix: '172.19.2.0/24'
          delegations: [
            {
              name: 'postgresql-delegation'
              properties: {
                serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers'
              }
            }
          ]
        }
      }
      {
        name: 'privateEndpointSubnet'
        properties: {
          addressPrefix: '172.19.3.0/24'
        }
      }
    ]
  }
}

resource vnetRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vnet.id, uami.id, networkContributorRoleId)
  scope: vnet
  properties: {
    roleDefinitionId: networkContributorRoleId
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

output vnetId string = vnet.id
output vnetName string = vnet.name
output apiServerSubnetId string = resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'apiServerSubnet')
output systemNodeSubnetId string = resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'systemNodeSubnet')
output userNodeSubnetId string = resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'userNodeSubnet')
output postgresSubnetId string = resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'postgresSubnet')
output privateEndpointSubnetId string = resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'privateEndpointSubnet')
output uamiId string = uami.id
output uamiPrincipalId string = uami.properties.principalId

