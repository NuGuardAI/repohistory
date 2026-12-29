import { NextResponse } from 'next/server';
import { getDb } from '@/lib/db';

export const dynamic = 'force-dynamic';

// Public, read-only totals for the NuGuard open-source repo, read by the nuguard.ai
// website to show its install count. The cron saves GitHub's 14-day clone window into
// the clones table every six hours, so this sum covers the whole tracked history, not
// just GitHub's last 14 days. It returns aggregate counts only and needs no sign-in:
// the middleware skips every /api path.
const NUGUARD_FULL_NAME = 'NuGuardAI/nuguard';
const NUGUARD_REPO_ID = 1186790942;

export async function GET() {
  try {
    const sql = getDb();
    const [row] = await sql<{ total: string | null; uniques: string | null; since: string | null; through: string | null }[]>`
      SELECT SUM(total)::text AS total,
             SUM(uniques)::text AS uniques,
             MIN(date)::text AS since,
             MAX(date)::text AS through
      FROM clones
      WHERE repo_id = ${NUGUARD_REPO_ID}
    `;

    return NextResponse.json(
      {
        repo: NUGUARD_FULL_NAME,
        clones: Number(row?.total ?? 0),
        uniqueClones: Number(row?.uniques ?? 0),
        since: row?.since ?? null,
        through: row?.through ?? null,
      },
      { headers: { 'Cache-Control': 'public, max-age=900, s-maxage=3600' } },
    );
  } catch (error) {
    console.error('[api/public/github-stats] query failed:', error instanceof Error ? error.message : String(error));
    return NextResponse.json({ error: 'unavailable' }, { status: 503, headers: { 'Cache-Control': 'no-store' } });
  }
}
