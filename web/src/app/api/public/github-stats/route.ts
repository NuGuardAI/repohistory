import { NextResponse } from 'next/server';
import { getDb } from '@/lib/db';

export const dynamic = 'force-dynamic';

const NUGUARD_FULL_NAME = 'NuGuardAI/nuguard';
const NUGUARD_REPO_ID = 1186790942;

const unavailable = () =>
  NextResponse.json({ error: 'unavailable' }, { status: 503, headers: { 'Cache-Control': 'no-store' } });

// Public: the middleware skips every /api path.
export async function GET() {
  try {
    const sql = getDb();
    const [row] = await sql<{ total: string | null; since: string | null; through: string | null }[]>`
      SELECT SUM(total)::text AS total,
             MIN(date)::text AS since,
             MAX(date)::text AS through
      FROM clones
      WHERE repo_id = ${NUGUARD_REPO_ID}
    `;

    if (!row?.since) return unavailable();

    return NextResponse.json(
      {
        repo: NUGUARD_FULL_NAME,
        clones: Number(row.total ?? 0),
        since: row.since,
        through: row.through,
      },
      { headers: { 'Cache-Control': 'public, max-age=900, s-maxage=3600' } },
    );
  } catch (error) {
    console.error('[api/public/github-stats] query failed:', error instanceof Error ? error.message : String(error));
    return unavailable();
  }
}
