import { NextResponse } from 'next/server';
import { getDb } from '@/lib/db';
import { getLiveCloneDays, mergeCloneDays, type CloneDay } from '@/utils/nuguard/clone-total';

export const dynamic = 'force-dynamic';

const NUGUARD_FULL_NAME = 'NuGuardAI/nuguard';
const NUGUARD_REPO_ID = 1186790942;

const unavailable = () =>
  NextResponse.json({ error: 'unavailable' }, { status: 503, headers: { 'Cache-Control': 'no-store' } });

// Public: the middleware skips every /api path.
export async function GET() {
  try {
    const sql = getDb();
    const [stored, live] = await Promise.all([
      sql<CloneDay[]>`
        SELECT date::text AS date, total
        FROM clones
        WHERE repo_id = ${NUGUARD_REPO_ID}
      `,
      getLiveCloneDays(NUGUARD_FULL_NAME),
    ]);

    if (stored.length === 0) return unavailable();

    const { clones, since, through } = mergeCloneDays(stored, live);

    return NextResponse.json(
      { repo: NUGUARD_FULL_NAME, clones, since, through },
      { headers: { 'Cache-Control': 'public, max-age=900, s-maxage=3600' } },
    );
  } catch (error) {
    console.error('[api/public/github-stats] query failed:', error instanceof Error ? error.message : String(error));
    return unavailable();
  }
}
