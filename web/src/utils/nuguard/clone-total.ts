import { getPinnedRepoOctokit } from '@/utils/octokit/get-pinned-repo-octokit';

export interface CloneDay {
  date: string;
  total: number;
}

export interface CloneTotal {
  clones: number;
  since: string | null;
  through: string | null;
}

// A day can be stored and live at once; keep the larger count so the total never drops below either source.
export function mergeCloneDays(stored: CloneDay[], live: CloneDay[]): CloneTotal {
  const byDate = new Map<string, number>();
  for (const { date, total } of [...stored, ...live]) {
    byDate.set(date, Math.max(byDate.get(date) ?? 0, total));
  }

  const dates = [...byDate.keys()].sort();
  let clones = 0;
  byDate.forEach((total) => {
    clones += total;
  });

  return {
    clones,
    since: dates[0] ?? null,
    through: dates[dates.length - 1] ?? null,
  };
}

export async function getLiveCloneDays(fullName: string): Promise<CloneDay[]> {
  const octokit = await getPinnedRepoOctokit();
  if (!octokit) return [];

  const [owner, repo] = fullName.split('/');
  try {
    const { data } = await octokit.request('GET /repos/{owner}/{repo}/traffic/clones', {
      owner,
      repo,
      request: { signal: AbortSignal.timeout(5000) },
    });
    return (data.clones ?? []).map((day) => ({ date: day.timestamp.split('T')[0], total: day.count }));
  } catch (error) {
    console.error('[clone-total] live GitHub clones failed:', error instanceof Error ? error.message : String(error));
    return [];
  }
}
