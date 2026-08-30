// Azure Container Apps Job: recurring trigger for GitHub traffic + NuGuard stats sync.
//
// Replaces the GitHub Actions scheduled workflow (.github/workflows/cron.yml), which
// GitHub silently auto-disabled on 2026-08-11 after 60 days with no repo commits — a
// policy that only applies to `schedule:`-triggered workflows. This job just calls the
// same, already-correct /api/cron/traffic and /api/cron/nuguard HTTP endpoints the
// GitHub Actions workflow used to call; no application/sync logic is duplicated here.
//
// Deliberately a standalone template (not merged into main.bicep): main.bicep's secure
// params (Postgres admin password, GitHub/auth secrets, Cloudflare/GA4 credentials) have
// no way to be safely re-supplied today (Azure doesn't allow reading back `@secure()`
// deployment parameter values), so re-running `az deployment group create` against the
// full main.bicep risks resetting or blanking already-live secrets. This template only
// touches the new job resource.
//
// This file documents the job as IaC. The live resource was created via `az containerapp
// job create` + `az containerapp job update --yaml` (see PR description / deploy notes)
// because the container's command/args contain dash-prefixed tokens (`-c`, curl flags)
// that the `az containerapp job create` flag parser cannot accept directly — the YAML
// path was used instead. Re-applying this template with `az deployment group create`
// requires passing `cronSecret` (pull the live value with:
// `az containerapp secret list --name repohistory --resource-group repohistory-rg
//   --show-values --query "[?name=='cron-secret'].value | [0]" -o tsv`).

param location string = 'eastus'
param appName string = 'repohistory'
param appUrl string = 'https://repohistory.blacksmoke-efb72e6e.eastus.azurecontainerapps.io'
param alertEmail string = 'alerts@nuguard.ai'

@secure()
param cronSecret string

resource caEnv 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: '${appName}-env'
}

resource cronJob 'Microsoft.App/jobs@2024-03-01' = {
  name: '${appName}-cron'
  location: location
  properties: {
    environmentId: caEnv.id
    configuration: {
      triggerType: 'Schedule'
      scheduleTriggerConfig: {
        cronExpression: '0 */6 * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
      replicaTimeout: 180
      replicaRetryLimit: 2
      secrets: [
        { name: 'cron-secret', value: cronSecret }
      ]
    }
    template: {
      containers: [
        {
          name: '${appName}-cron'
          image: 'docker.io/curlimages/curl:8.10.1'
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            { name: 'APP_URL', value: appUrl }
            { name: 'CRON_SECRET', secretRef: 'cron-secret' }
          ]
          command: ['/bin/sh', '-c']
          args: [
            '''
            set -u
            echo "[cron] $(date -u +%FT%TZ) starting sync run"

            echo "[cron] calling /api/cron/traffic"
            code1=$(curl -sS --retry 3 --retry-delay 5 --retry-connrefused --max-time 60 \
              -o /tmp/traffic.out -w "%{http_code}" \
              -X POST -H "x-cron-secret: $CRON_SECRET" "$APP_URL/api/cron/traffic")
            echo "[cron] traffic endpoint returned HTTP $code1: $(cat /tmp/traffic.out 2>/dev/null)"

            echo "[cron] calling /api/cron/nuguard"
            code2=$(curl -sS --retry 3 --retry-delay 5 --retry-connrefused --max-time 60 \
              -o /tmp/nuguard.out -w "%{http_code}" \
              -X POST -H "x-cron-secret: $CRON_SECRET" "$APP_URL/api/cron/nuguard")
            echo "[cron] nuguard endpoint returned HTTP $code2: $(cat /tmp/nuguard.out 2>/dev/null)"

            ok1=1; case "$code1" in 2??) ok1=0 ;; esac
            ok2=1; case "$code2" in 2??) ok2=0 ;; esac

            echo "[cron] run complete: traffic_http=$code1 nuguard_http=$code2"
            exit $((ok1 | ok2))
            '''
          ]
        }
      ]
    }
  }
}

// ── Alerting: notify on any failed cron job execution ───────────────────────
resource cronAlerts 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: '${appName}-cron-alerts'
  location: 'global'
  properties: {
    groupShortName: 'cronalert'
    enabled: true
    emailReceivers: [
      { name: 'alerts', emailAddress: alertEmail, useCommonAlertSchema: false }
    ]
  }
}

resource cronFailedAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${appName}-cron-failed'
  location: 'global'
  properties: {
    description: 'Fires when the ${appName}-cron Container Apps Job (GitHub traffic + NuGuard sync) has a failed execution.'
    severity: 2
    enabled: true
    scopes: [cronJob.id]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'cond0'
          metricName: 'Executions'
          timeAggregation: 'Total'
          operator: 'GreaterThan'
          threshold: 0
          dimensions: [
            { name: 'state', operator: 'Include', values: ['Failed'] }
          ]
        }
      ]
    }
    actions: [
      { actionGroupId: cronAlerts.id }
    ]
  }
}

output jobId string = cronJob.id
output alertActionGroupId string = cronAlerts.id
