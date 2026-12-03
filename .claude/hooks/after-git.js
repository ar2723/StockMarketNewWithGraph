// PostToolUse(Bash|PowerShell) 훅: git commit / main push 직후 test-runner 에이전트 호출을 메인 에이전트에게 알린다.
// 훅은 에이전트를 직접 띄울 수 없으므로 additionalContext 로 지시를 주입한다.
const { execSync } = require('child_process');
const fs = require('fs');
const path = require('path');
const os = require('os');

// 진단 로그: 훅이 실행됐는지, 무엇을 출력했는지 남긴다(.gitignore 대상). 64KB 넘으면 새로 시작.
const LOG = path.join(__dirname, 'after-git.log');
const log = (line) => {
  try {
    if (fs.existsSync(LOG) && fs.statSync(LOG).size > 64 * 1024) fs.unlinkSync(LOG);
    fs.appendFileSync(LOG, `${new Date().toISOString()} ${line}\n`);
  } catch {}
};

const PROJECT_DIR = process.env.CLAUDE_PROJECT_DIR || process.cwd();
let gitDir = PROJECT_DIR; // git 명령이 실제로 실행된 저장소. 아래에서 명령을 보고 정한다
const git = (args, cwd = gitDir) => {
  try {
    return execSync(`git ${args}`, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  } catch {
    return '';
  }
};

// 경로 문자열을 절대 경로로: 따옴표, ~, $HOME, $env:USERPROFILE, Git Bash 의 /c/... 를 처리한다
const resolvePath = (p, base) => {
  p = p.replace(/^(["'])(.*)\1$/, '$2');
  p = p.replace(/^(~|\$HOME|\$\{HOME\}|\$env:USERPROFILE|\$env:HOME)(?=$|[\\/])/i, os.homedir());
  p = p.replace(/^\/([a-zA-Z])(?=\/|$)/, '$1:');
  return path.resolve(base, p);
};
const toplevel = (dir) => git('rev-parse --show-toplevel', dir).replace(/\\/g, '/').toLowerCase();

// git 이 실행된 디렉터리: 해당 git 의 -C 인자 > 그 앞의 마지막 cd/Set-Location/pushd > 훅 입력의 cwd
const commandDir = (cmd, gitIndex, gitText, base) => {
  const dashC = gitText.match(/\s-C\s+("[^"]+"|'[^']+'|\S+)/);
  if (dashC) return resolvePath(dashC[1], base);
  const before = cmd.slice(0, gitIndex);
  const cds = [...before.matchAll(/(?:^|[;&|(])\s*(?:cd|Set-Location|sl|pushd)\s+(?:-LiteralPath\s+|-Path\s+)?("[^"]+"|'[^']+'|[^\s;&|]+)/gi)];
  return cds.length ? resolvePath(cds[cds.length - 1][1], base) : base;
};

let raw = '';
process.stdin.on('data', (c) => (raw += c));
process.stdin.on('end', () => {
  let cmd = '';
  let tool = '?';
  let baseCwd = PROJECT_DIR;
  try {
    const input = JSON.parse(raw);
    cmd = input.tool_input?.command || '';
    tool = input.tool_name || '?';
    baseCwd = input.cwd || PROJECT_DIR;
  } catch (e) {
    log(`stdin 파싱 실패: ${e.message} (${raw.length}바이트)`);
    return;
  }
  const brief = cmd.split(/\r?\n/)[0].slice(0, 100);

  // 명령의 시작이나 ; && || | 뒤에 오는 git 만 본다(문자열 안의 "git push" 오탐 방지).
  const GIT = String.raw`(?:^|[;&|(])\s*git(?:\s+-[cC]\s+(?:"[^"]+"|'[^']+'|\S+))*\s+`;
  const commitMatch = cmd.match(new RegExp(GIT + String.raw`commit\b`));
  const isCommit = !!commitMatch && !/--dry-run/.test(cmd);
  const pushMatch = cmd.match(new RegExp(GIT + String.raw`push\b([^;&|]*)`));
  const isPush = !!pushMatch && !/--dry-run|\s-n\b/.test(pushMatch[1]);
  if (!isCommit && !isPush) {
    if (/\bgit\b/.test(cmd)) log(`[${tool}] 해당 없음: ${brief}`);
    return;
  }

  // 다른 저장소(~/.claude 등)에서 한 commit/push 는 이 프로젝트 테스트와 무관하므로 무시한다
  const m = commitMatch || pushMatch;
  gitDir = commandDir(cmd, m.index, m[0], baseCwd);
  const target = toplevel(gitDir);
  if (target !== toplevel(PROJECT_DIR)) {
    log(`[${tool}] 다른 저장소(${target || gitDir}): ${brief}`);
    return;
  }

  const branch = git('rev-parse --abbrev-ref HEAD');
  const head = git('rev-parse --short HEAD');
  const messages = [];

  if (isCommit) {
    const files = git('diff-tree --no-commit-id --name-only -r --root HEAD').split('\n').filter(Boolean);
    const docsOnly = files.length > 0 && files.every((f) => /\.md$|^docs\/|^\.claude\/|^\.git(ignore|attributes)$|^\.env\.example$/.test(f));
    if (docsOnly) {
      messages.push(`[test-runner 훅] 커밋 ${head}(${branch})은 문서/에이전트 설정만 바뀌어 local 테스트를 생략한다.`);
    } else {
      messages.push(
        `[test-runner 훅] 커밋 ${head}(${branch})이 생성됐다. 다음 작업 전에 Agent 도구로 subagent_type "test-runner"를 호출한다. ` +
          `프롬프트: "local 모드, 범위 HEAD~1..HEAD(첫 커밋이면 HEAD 하나)". 변경 파일 ${files.length}개: ${files.slice(0, 15).join(', ')}${files.length > 15 ? ' ...' : ''}`
      );
    }
  }

  // 위치 인자: [remote, refspec...]. refspec 이 있으면 그 목적지로, 없으면 현재 브랜치로 판단한다.
  const pushArgs = isPush ? pushMatch[1].trim().split(/\s+/).filter((a) => a && !a.startsWith('-')) : [];
  const refspecs = pushArgs.slice(1);
  const pushedMaster =
    isPush &&
    !/--delete|\s-d\b/.test(pushMatch[1]) &&
    (refspecs.length
      ? refspecs.some((r) => /^\+?(?:[^:]*:)?(?:refs\/heads\/)?main$/.test(r) || (r === 'HEAD' && branch === 'main'))
      : branch === 'main');
  if (pushedMaster) {
    messages.push(
      `[test-runner 훅] main 이 push 됐다(${head}). .github/workflows 에 배포 워크플로가 있으면 운영 배포가 시작된다. Agent 도구로 subagent_type "test-runner"를 호출한다. ` +
        `프롬프트: "deploy 모드, 대상 커밋 ${head}". 배포 워크플로가 아직 없으면 CI 결과만 확인한다. 문서/설정만 push 했다면 에이전트 대신 \`bash scripts/smoke.sh --quick\` 만 실행해도 된다.`
    );
  }

  log(`[${tool}] commit=${isCommit} push=${isPush} main=${pushedMaster}: ${brief}\n    -> ${messages.join(' | ') || '(출력 없음)'}`);
  if (messages.length === 0) return;
  process.stdout.write(
    JSON.stringify({ hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext: messages.join('\n') } })
  );
});
