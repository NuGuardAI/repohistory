import { getDb } from '@/lib/db';

interface CfDailyNode {
  dimensions: { date: string };
  sum: { pageViews: number; requests: number; bytes: number };
  uniq: { uniques: number };
}

interface CfCountryNode {
  dimensions: { clientCountryName: string; date: string };
  count: number;
}

interface CfUrlNode {
  dimensions: { clientRequestPath: string; date: string };
  count: number;
}

interface CfGraphQLResponse {
  data?: {
    viewer?: {
      zones?: Array<{
        httpRequests1dGroups?: CfDailyNode[];
        countryGroups?: CfCountryNode[];
        urlGroups?: CfUrlNode[];
      }>;
    };
  };
  errors?: Array<{ message: string }>;
}

function lastNDays(n: number): { since: string; until: string } {
  const until = new Date();
  const since = new Date();
  since.setDate(since.getDate() - n);
  return {
    since: since.toISOString().split('T')[0],
    until: until.toISOString().split('T')[0],
  };
}

// httpRequestsAdaptiveGroups (per-country / per-URL breakdown) is capped at a
// 1-day query range on this zone's plan, unlike httpRequests1dGroups below —
// so it's queried for a single completed day (yesterday) per run, and history
// accumulates day by day through the existing ON CONFLICT upserts.
function yesterday(): string {
  const d = new Date();
  d.setDate(d.getDate() - 1);
  return d.toISOString().split('T')[0];
}

export async function fetchCloudflare(): Promise<boolean> {
  const token = process.env.CLOUDFLARE_API_TOKEN;
  const zoneId = process.env.CLOUDFLARE_ZONE_ID;

  if (!token || !zoneId) {
    return false;
  }

  const sql = getDb();
  const { since, until } = lastNDays(30);
  const day = yesterday();

  // Single GraphQL request covering daily totals, per-country breakdown, and top URLs
  const query = `
    query {
      viewer {
        zones(filter: { zoneTag: "${zoneId}" }) {
          httpRequests1dGroups(
            limit: 40
            filter: { date_geq: "${since}", date_leq: "${until}" }
            orderBy: [date_ASC]
          ) {
            dimensions { date }
            sum { pageViews requests bytes }
            uniq { uniques }
          }
          countryGroups: httpRequestsAdaptiveGroups(
            limit: 500
            filter: { date_geq: "${day}", date_leq: "${day}" }
          ) {
            count
            dimensions { clientCountryName date }
          }
          urlGroups: httpRequestsAdaptiveGroups(
            limit: 50
            filter: { date_geq: "${day}", date_leq: "${day}" }
            orderBy: [count_DESC]
          ) {
            count
            dimensions { clientRequestPath date }
          }
        }
      }
    }
  `;

  const res = await fetch('https://api.cloudflare.com/client/v4/graphql', {
    method: 'POST',
    headers: {
      'Authorization': `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ query }),
  });

  if (!res.ok) {
    throw new Error(`Cloudflare GraphQL request failed: ${res.status}`);
  }

  const body = await res.json() as CfGraphQLResponse;

  if (body.errors?.length) {
    throw new Error(`Cloudflare GraphQL errors: ${body.errors.map(e => e.message).join(', ')}`);
  }

  const zone = body.data?.viewer?.zones?.[0];
  if (!zone) return false;

  // Daily totals
  const dailyRows = (zone.httpRequests1dGroups ?? []).map(node => ({
    date: node.dimensions.date,
    page_views: node.sum.pageViews,
    unique_visitors: node.uniq.uniques,
    requests: node.sum.requests,
    bandwidth_bytes: node.sum.bytes,
  }));

  if (dailyRows.length > 0) {
    await sql`
      INSERT INTO nuguard_cf_daily ${sql(dailyRows, 'date', 'page_views', 'unique_visitors', 'requests', 'bandwidth_bytes')}
      ON CONFLICT (date) DO UPDATE SET
        page_views      = EXCLUDED.page_views,
        unique_visitors = EXCLUDED.unique_visitors,
        requests        = EXCLUDED.requests,
        bandwidth_bytes = EXCLUDED.bandwidth_bytes
    `;
  }

  // Per-country breakdown. httpRequestsAdaptiveGroups doesn't expose a uniq
  // field (unlike httpRequests1dGroups), so unique_visitors is left at the
  // schema default (0) here — only request counts are available per-country.
  const countryRows = (zone.countryGroups ?? [])
    .filter(n => n.dimensions.clientCountryName?.length === 2)
    .map(node => ({
      date: node.dimensions.date,
      country_code: node.dimensions.clientCountryName,
      requests: node.count,
      unique_visitors: 0,
    }));

  if (countryRows.length > 0) {
    await sql`
      INSERT INTO nuguard_cf_countries ${sql(countryRows, 'date', 'country_code', 'requests', 'unique_visitors')}
      ON CONFLICT (date, country_code) DO UPDATE SET
        requests        = EXCLUDED.requests,
        unique_visitors = EXCLUDED.unique_visitors
    `;
  }

  // Top URLs by request count (see note above: no uniq field available here)
  const urlRows = (zone.urlGroups ?? [])
    .filter(n => n.dimensions.clientRequestPath)
    .map(node => ({
      date: node.dimensions.date,
      url_path: node.dimensions.clientRequestPath,
      requests: node.count,
      unique_visitors: 0,
    }));

  if (urlRows.length > 0) {
    await sql`
      INSERT INTO nuguard_cf_urls ${sql(urlRows, 'date', 'url_path', 'requests', 'unique_visitors')}
      ON CONFLICT (date, url_path) DO UPDATE SET
        requests        = EXCLUDED.requests,
        unique_visitors = EXCLUDED.unique_visitors
    `;
  }

  console.log(`Cloudflare: upserted ${dailyRows.length} daily, ${countryRows.length} country, ${urlRows.length} URL rows`);
  return true;
}
