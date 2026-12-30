// Session worktrees (EnterWorktree, claude --worktree) for local-offload.
//
// Claude Code cannot check a worktree that a WorktreeCreate hook made: ExitWorktree refuses
// to remove it, clean or not, until it is called again with discard_changes. For a worktree
// that a plugin made it asks the plugin instead, so this module makes them, with the same
// scripts as the WorktreeCreate / WorktreeRemove hooks, and reports what they hold.
// Subagents' worktrees and folders outside a git repository pass on to those hooks.
import type { EngineInterface, Register } from 'claude-code'

const VCS = 'local-offload'

const script = ($: EngineInterface, name: string, input: object) =>
  $.process.run([`${$.plugin.root}/../hooks/${name}`], {
    cwd: '/',
    stdin: JSON.stringify(input),
    timeoutMs: 60_000,
  })

export const register: Register = on => {
  on('vcs.isolate', { for: 'session' }, async ($, e, next) => {
    const repo = await $.process.run(['git', '-C', e.from, 'rev-parse', '--git-dir'])
    if (repo.exitCode !== 0) return next(e)
    const made = await script($, 'worktree-create.sh', { cwd: e.from, name: e.name })
    const path = made.stdout.trim()
    if (made.exitCode !== 0 || path === '') {
      return { deny: made.stderr.trim() || 'local-offload: the worktree could not be created' }
    }
    const head = await $.process.run(['git', '-C', path, 'branch', '--show-current'])
    const branch = head.stdout.trim()
    return branch === '' ? { path, vcs: VCS } : { path, vcs: VCS, branch }
  })

  on('vcs.status', { vcs: VCS }, async ($, e) => {
    const ran = await script($, 'worktree-status.sh', { worktree_path: e.path })
    return ran.exitCode === 0
      ? JSON.parse(ran.stdout)
      : { unknown: ran.stderr.trim() || 'git could not read the worktree' }
  })

  on('vcs.release', { vcs: VCS }, async ($, e) => {
    const ran = await script($, 'worktree-remove.sh', { worktree_path: e.path })
    const said = ran.stderr.trim()
    if (ran.exitCode !== 0) return { kept: said || 'git did not remove the worktree' }
    return said === '' ? { isReleased: true } : { isReleased: true, note: said.split('\n')[0] }
  })
}
