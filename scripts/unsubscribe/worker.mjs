import { execFile } from 'node:child_process';
import { constants } from 'node:fs';
import { access, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { publicURL, makeProxy } from './public-proxy.mjs';

const here = dirname(fileURLToPath(import.meta.url));

export async function browserExecutable(resources = here, installedChrome = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome') {
  const bundled = join(resources, 'chrome-mac-arm64', 'Google Chrome for Testing.app', 'Contents', 'MacOS', 'Google Chrome for Testing');
  for (const candidate of [bundled, installedChrome]) {
    try {
      await access(candidate, constants.X_OK);
      return candidate;
    } catch (error) {
      if (!['ENOENT', 'EACCES', 'ENOTDIR'].includes(error.code)) throw error;
    }
  }
  return null;
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const activeChildren = new Set();
let stopWorker = () => { for (const child of activeChildren) child.kill('SIGKILL'); };
const trim = value => String(value || '').trim().replace(/\s+/gu, ' ').toLowerCase();
const marketing = /marketing|promo(?:tion)?|werbung|werbe|angebote|newsletter|newsletters|weekly digest|product updates|special offers/i;
const masterMarketing = /marketing|promo(?:tion)?|werbung|werbe/i;
const neutralReason = /^(?:prefer not to (?:say|answer)|skip|no reason|keine angabe|überspringen|i no longer want (?:these|marketing) emails|ich möchte keine werbe.mails (?:mehr )?(?:erhalten|bekommen))$/i;
const unsubscribe = /\bunsubscribe\b|opt[ -]?out|abmeld|abbestell|austragen/i;
const all = /\b(all|every|alle[nsr]?)\b/i;
const critical = /order|receipt|invoice|security|password|zahlung|sicherheit|bestellung|rechnung|delete|löschen|purchase|abrechnung|transaction|transaktion|account(?:\s+(?:alerts?|notifications?|settings))|konto/i;
const stop = /\b(?:captcha|verify (?:that )?you are human|prove you are human|sicherheitsabfrage|bestätigen sie, dass sie ein mensch sind)\b/i;

function summary(text) {
  const lines = text.split(/[\r\n]+/).map(trim).filter(line => line.length <= 420);
  // A positive declaration must describe a completed opt-out; ignore questions and hypotheticals.
  const confirmed = lines.find(line => !/[?"“”]/.test(line) &&
    !/\b(?:if|unless|when|once|after|example|would|wenn|falls|sobald|beispiel)\b/i.test(line) &&
    /^(?:(?:thank you|success|done)[!.:, ]+)?(?:(?:you(?:'ve| have) (?:been )?|you(?:'re| are) (?:now |already )?|successfully |already )(?:(?:successfully|already) )?unsubscribed\b|(?:unsubscribe|unsubscription) (?:successful|confirmed|complete)\b|(?:your|this) (?:email address|subscription) (?:has been|was) (?:removed|cancelled|canceled)\b|you (?:will|shall) (?:no longer|not) receive (?:any (?:more|further) )?(?:(?:our|these|this|marketing|promotional|newsletter|email)\b)|(?:sie (?:wurden|sind) (?:jetzt |bereits |erfolgreich )?(?:vom newsletter |von .{1,40} )?abgemeldet|(?:abmeldung|abbestellung) (?:war )?erfolgreich|erfolgreich abgemeldet)\b)/i.test(line));
  return {
    confirmed: Boolean(confirmed),
    allMarketing: Boolean(confirmed && masterMarketing.test(confirmed) && all.test(confirmed)),
    awaiting: lines.some(l => /(?:we (?:have |'ve )?(?:sent|received) (?:you |your )?(?:a |an )?(?:confirmation (?:email|link)|unsubscribe request)|check your (?:email|inbox) to confirm|your (?:unsubscribe )?request (?:has been|was) received|bestätigung(?:slink|smail) (?:wurde |ist )?vers[ae]ndet)/i.test(l)),
    guard: stop.test(text), scoped: unsubscribe.test(text) || /(?:email|newsletter|marketing) preferences|newsletter.einstellungen/i.test(text)
  };
}

// Use visible result text outside quoted content, navigation and FAQ sections.
async function status(page) {
  const view = await page.locator('body').evaluate(body => {
    const excluded = 'blockquote,q,aside,nav,footer,details,script,style,template,[hidden],[aria-hidden=true]';
    const result = [];
    const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
    while (walker.nextNode() && result.length < 400) {
      const parent = walker.currentNode.parentElement;
      if (!parent || parent.closest(excluded) || !parent.checkVisibility()) continue;
      const section = parent.closest('section,article,main');
      const heading = section?.querySelector('h1,h2') || body.querySelector('h1');
      if (/faq|frequently asked|häufige fragen/i.test(heading?.innerText || '')) continue;
      const block = parent.closest('h1,h2,h3,p,div,li,[role=status],[role=alert]') || parent;
      if (!block.querySelector(excluded) && !result.includes(block)) result.push(block);
    }
    return result.map(el => el.innerText).join('\n').slice(0,40000);
  });
  return summary(view);
}

function classify(c, state) {
  const label = trim(c.label);
  const reversesOptOut = /resubscribe|widerrufen|rückgängig|cancel (?:my )?unsubscribe|stay subscribed|(?:do not|don.t|not to) unsubscribe|nicht abmelden|angemeldet bleiben/i;
  const ambiguousMaster = /(?:all|every) (?:e-?mails?|messages?|communications?)\b|alle[nr]? (?:e-mails|nachrichten|mitteilungen)\b/i;
  if (critical.test(label) || reversesOptOut.test(label) || ambiguousMaster.test(label)) return;
  if (c.type === 'select-one' && c.required && !c.filled && c.neutralIndex >= 0) return 'skipReason';
  if (!label) return;
  if (c.type === 'email') return c.required && !c.filled ? 'recipient' : undefined;
  if (['text', 'tel', 'password', 'file', 'hidden'].includes(c.type)) return;
  if (c.type === 'checkbox' || c.type === 'radio' || c.role === 'checkbox' || c.role === 'radio') {
    if (unsubscribe.test(label) && !c.checked) {
      if (all.test(label) && !marketing.test(label)) return;
      return all.test(label) && masterMarketing.test(label) ? 'allMarketingOptOut' : 'newsletterOptOut';
    }
    if (c.checked && marketing.test(label) && !unsubscribe.test(label) && c.type !== 'radio' && c.role !== 'radio') return 'disableMarketingStream';
    if (!c.checked && c.required && neutralReason.test(label)) return 'skipReason';
    return;
  }
  if (unsubscribe.test(label)) {
    if (all.test(label) && !marketing.test(label)) return;
    return all.test(label) && masterMarketing.test(label) ? 'allMarketing' : 'unsubscribe';
  }
  if (/manage (?:your )?(?:email |newsletter |marketing )?(?:preferences|subscriptions)|(?:newsletter|e-mail).einstellungen|präferenzen verwalten/i.test(label)) return 'preferences';
  if (!state.scoped) return;
  if (/^(?:confirm|confirm selection|bestätigen|weiter|continue|next)$/i.test(label)) return 'continue';
  if (/^(?:save(?: (?:my |your )?(?:changes|preferences|settings))?|speichern|(?:einstellungen|änderungen) speichern|update (?:my )?preferences)$/i.test(label) && state.changed) return 'save';
  if (/^(?:skip(?: survey)?|überspringen|keine angabe)$/i.test(label)) return 'skip';
}

// All page strings and element handles stay in the local worker. Only enumerated semantic
// roles, current state, and integer control IDs leave the machine via the decision function.
async function inspect(page, changed) {
  const text = (await page.locator('body').innerText({timeout: 5000})).slice(0, 40_000);
  const state = {...await status(page), scoped: summary(text).scoped, changed};
  if (await page.locator('input[type=password]:visible,iframe[src*="captcha" i]:visible').count()) state.guard = true;
  const selector = 'a[href],button,input,select,[role="button"],[role="checkbox"],[role="radio"]';
  const controls = [], settings = new Map();
  if (state.guard || state.confirmed || state.awaiting || !state.scoped || !publicURL(page.url())) return {state, controls, settings};
  for (const handle of (await page.locator(selector).elementHandles()).slice(0, 180)) {
    if (!await handle.isVisible() || !await handle.isEnabled()) continue;
    const c = await handle.evaluate(el => ({
      label: el.getAttribute('aria-label') || [...(el.labels || [])].map(l => l.innerText).join(' ') ||
        el.innerText || (['button', 'submit'].includes(el.type) ? el.value : '') || el.getAttribute('title') || (el.type === 'email' ? 'email' : ''),
      role: el.getAttribute('role'), type: el.type, checked: el.checked || el.getAttribute('aria-checked') === 'true',
      required: el.required || el.getAttribute('aria-required') === 'true', filled: Boolean(el.value),
      options: el.options ? [...el.options].map(option => option.label) : [],
      href: el.tagName === 'A' ? el.href : null,
    }));
    if (c.href && !publicURL(c.href)) continue;
    c.neutralIndex = c.options.findIndex(option => neutralReason.test(trim(option)));
    const key = trim(c.label);
    const toggle = ['checkbox','radio'].includes(c.type) || ['checkbox','radio'].includes(c.role);
    if (toggle && key) settings.set(key, settings.has(key) ? null : Boolean(c.checked));
    const kind = classify(c, state);
    if (kind) controls.push({id: controls.length, kind, key, handle, neutralIndex: c.neutralIndex, toggle});
  }
  return {state, controls, settings};
}

function runCodex(executable, args, stdin, directory, timeout) {
  return new Promise((resolve, reject) => {
    const child = execFile(executable, args, {cwd: directory, timeout, killSignal: 'SIGKILL', maxBuffer: 128 * 1024,
      env: {HOME: process.env.HOME, PATH: dirname(process.execPath) + ':/usr/bin:/bin', TMPDIR: directory,
        ...(process.env.CODEX_HOME ? {CODEX_HOME: process.env.CODEX_HOME} : {})}}, (error, stdout) => {
      activeChildren.delete(child);
      if (error) reject(new Error('CLI unavailable')); else resolve(stdout);
    });
    activeChildren.add(child);
    child.stdin.on('error', () => {});
    child.stdin.end(stdin);
  });
}

export async function codexDecision(codex, directory, controls) {
  const args = ['-a','never','exec','--ephemeral','--ignore-user-config','--ignore-rules','--skip-git-repo-check',
    '--sandbox','read-only','--color','never','-c','web_search="disabled"','-c','project_doc_max_bytes=0',
    '--output-schema',join(here,'decision.schema.json')];
  for (const feature of ['shell_tool','unified_exec','apps','plugins','hooks','browser_use','computer_use','multi_agent','code_mode','tool_search','skill_mcp_dependency_install']) {
    args.push('--disable', feature);
  }
  const instruction = 'You choose the next control in a newsletter unsubscribe workflow. Pick an explicit master marketing opt-out if offered. Otherwise disable each offered marketing stream, enter the recipient if required, and save or confirm. Open preferences if needed. Skip surveys. Never subscribe. Return -1 if unsure. Only these enumerated controls are available: ';
  const response = await runCodex(codex, [...args, '-'], instruction + JSON.stringify(controls), directory, 45000);
  const selected = JSON.parse(response);
  if (!Number.isInteger(selected.control)) throw new Error('Invalid decision');
  return selected.control;
}

function matchesSettings(actual, expected) {
  for (const [label, value] of expected) if (value === null || actual.get(label) !== value) return false;
  return true;
}

export async function automate(page, recipient, decide) {
  let changed = false, entire = false;
  const seen = new Map(), expected = new Map(), protectedSettings = new Map();
  for (let step = 0; step < 20; step++) {
    const {state, controls, settings} = await inspect(page, changed);
    if (state.confirmed) return {status: 'confirmed', allMarketing: state.allMarketing || entire};
    if (state.awaiting) return {status: 'requested'};
    if (state.guard) return {status: 'needsUser'};
    if (!controls.length) {
      // Give a client-rendered confirmation a chance to replace the form.
      for (let i = 0; i < 4; i++) {
        await sleep(350);
        const result = await status(page);
        if (result.confirmed) return {status: 'confirmed', allMarketing: result.allMarketing || entire};
        if (result.awaiting) return {status: 'requested'};
      }
      return {status:'needsUser'};
    }
    const offered = controls.filter(c => {
      if (!seen.has(page.url())) return true;
      return !seen.get(page.url()).has(c.kind + ':' + c.id);
    });
    if (!offered.length) return {status:'needsUser'};
    const choice = await decide(offered.map(({id, kind}) => ({id, kind})));
    const action = offered.find(c => c.id === choice);
    if (!action) return {status: 'needsUser'};
    if (!seen.has(page.url())) seen.set(page.url(), new Set());
    // Preference toggles can disappear or shift on the same SPA page.
    if (!action.toggle) seen.get(page.url()).add(action.kind + ':' + action.id);
    if (action.kind === 'recipient') {
      if (!recipient || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(recipient)) return {status: 'needsUser'};
      await action.handle.fill(recipient, {timeout: 4000});
    } else if (action.kind === 'skipReason' && action.neutralIndex >= 0) {
      await action.handle.selectOption({index: action.neutralIndex});
    } else {
      if (action.toggle && !changed) {
        for (const [label, value] of settings) if (critical.test(label)) protectedSettings.set(label, value);
      }
      const pageURL = page.url();
      const saving = action.kind === 'save' && expected.size > 0;
      if (saving && !matchesSettings(settings, protectedSettings)) return {status:'needsUser'};
      // Match the publisher's write response. A generic Continue or successful GET alone
      // does not establish that the server changed the subscription.
      const saved = saving ? page.waitForResponse(response => {
        const req = response.request();
        return response.ok() && ['POST','PATCH','PUT'].includes(req.method()) &&
          new URL(response.url()).origin === new URL(pageURL).origin &&
          (req.isNavigationRequest() || /prefer|consent|newsletter|unsubscribe|abmeld|settings|opt.out|subscription/i.test(new URL(response.url()).pathname));
      }, {timeout:3000}).then(() => true, () => false) : undefined;
      await action.handle.click({timeout: 5000});
      if (action.toggle) {
        changed = true;
        expected.set(action.key, action.kind !== 'disableMarketingStream');
      }
      if (['allMarketing','allMarketingOptOut'].includes(action.kind)) entire = true;
      if (saved && await saved) {
        const result = await status(page);
        if (result.confirmed) return {status:'confirmed', allMarketing:result.allMarketing || entire};
        if (result.awaiting) return {status:'requested'};
        // Read a fresh GET of the preferences in a new tab; reloading the current page can replay a POST.
        const check = await page.context().newPage();
        try {
          const loaded = await check.goto(pageURL, {waitUntil:'domcontentloaded', timeout:8000});
          if (loaded?.ok()) {
            const readback = await inspect(check, false);
            if (matchesSettings(readback.settings, expected) && matchesSettings(readback.settings, protectedSettings)) {
              return {status:'confirmed',allMarketing:entire};
            }
          }
        } finally { await check.close(); }
        return {status:'needsUser'};
      }
    }
    await page.waitForLoadState('domcontentloaded', {timeout: 3500}).catch(() => {});
    await sleep(350);
  }
  return {status:'needsUser'};
}

async function main(input) {
  const checking = input.operation === 'checkBrowser';
  if (!checking && !publicURL(input.url)) return {status:'blocked'};
  const manual = !checking && input.manual === true;
  if (!checking && !manual && !input.codex) return {status:'unavailable'};
  if (!manual) {
    try {
      const schema = JSON.parse(await readFile(join(here, 'decision.schema.json'), 'utf8'));
      if (schema.properties?.control?.type !== 'integer' || !schema.required?.includes('control')) {
        return {status:'helperMissing'};
      }
    } catch { return {status:'helperMissing'}; }
  }
  const executablePath = await browserExecutable();
  if (!executablePath) return {status:'browserMissing'};
  const directory = await mkdtemp(join(tmpdir(),'daymail-unsubscribe-'));
  let browser, proxy;
  stopWorker = async () => {
    for (const child of activeChildren) child.kill('SIGKILL');
    await browser?.close().catch(() => {});
    proxy?.close();
    await rm(directory, {recursive:true,force:true});
  };
  try {
    if (!manual && !checking) {
      try { await runCodex(input.codex, ['login','status'], '', directory, 8000); }
      catch { return {status:'unavailable'}; }
    }
    let chromium, context;
    try { ({chromium} = await import('./playwright/driver/package/index.mjs')); }
    catch { return {status:'helperMissing'}; }
    try {
      proxy = await makeProxy({offline:checking});
      browser = await chromium.launch({executablePath, headless: !manual, chromiumSandbox: true,
        ...(checking ? {timeout: 10000} : {}),
        handleSIGINT:false, handleSIGHUP:false, handleSIGTERM:false,
        proxy: {server: proxy.server, bypass:'<-loopback>'}, args:['--disable-quic','--disable-background-networking',
          '--force-webrtc-ip-handling-policy=disable_non_proxied_udp','--disable-extensions','--disable-sync']});
      context = await browser.newContext({acceptDownloads:false,serviceWorkers:'block', offline:checking,
        storageState: manual ? input.resume?.storage : undefined, permissions:[]});
      if (checking) {
        const page = await context.newPage();
        const blank = await page.evaluate(() => location.href === 'about:blank');
        return {status:blank ? 'ready' : 'launchFailed'};
      }
    } catch { return {status:'launchFailed'}; }
    await context.route('**/*', route => {
      const req = route.request();
      return publicURL(req.url()) && (manual || !['image','media','font'].includes(req.resourceType())) ?
        route.continue() : route.abort();
    });
    await context.routeWebSocket('**/*', socket => socket.close());
    const page = await context.newPage();
    page.on('popup', popup => { void popup.close().catch(() => {}); });
    const resumeURL = manual && publicURL(input.resume?.url) ? input.resume.url : input.url;
    await page.goto(resumeURL, {waitUntil:'domcontentloaded',timeout:20000});
    if (manual) {
      await page.bringToFront();
      for (let i = 0; i < 1200 && !page.isClosed(); i++) {
        if (publicURL(page.url())) {
          const state = await status(page).catch(() => ({}));
          if (state.confirmed) return {status:'confirmed', allMarketing:state.allMarketing};
          if (state.awaiting) return {status:'requested'};
        }
        await sleep(500);
      }
      return {status:'needsUser'};
    }
    let result;
    try { result = await automate(page, input.recipient, controls => codexDecision(input.codex, directory, controls)); }
    catch { result = {status:'needsUser'}; }
    if (result.status === 'needsUser' && publicURL(page.url())) {
      const storage = await context.storageState();
      if (JSON.stringify(storage).length <= 128000) result.resume = {url:page.url(),storage};
    }
    return result;
  } finally { await stopWorker(); }
}

if (import.meta.main) {
  // Closing the parent also closes the browser/driver. No site or model output goes to a log.
  for (const signal of ['SIGTERM','SIGHUP','SIGINT']) {
    process.once(signal, async () => { await stopWorker(); process.exit(1); });
  }
  const parent = process.ppid;
  const monitor = setInterval(() => { if (process.ppid !== parent) process.kill(process.pid,'SIGTERM'); }, 1000);
  monitor.unref();
  let deadline;
  try {
    let source = '';
    for await (const chunk of process.stdin) {
      source += chunk;
      if (source.length > 200000) throw new Error('Invalid request');
    }
    const input = JSON.parse(source);
    const timeout = input.operation === 'checkBrowser' ? 15000 : input.manual ? 660000 : 240000;
    deadline = setTimeout(() => process.kill(process.pid, 'SIGTERM'), timeout);
    process.stdout.write(JSON.stringify(await main(input)));
  } catch { process.stdout.write('{"status":"needsUser"}'); }
  finally { clearInterval(monitor); clearTimeout(deadline); }
}
