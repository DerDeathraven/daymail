import assert from 'node:assert/strict';
import { test } from 'node:test';
import { spawnSync } from 'node:child_process';
import { copyFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import net from 'node:net';
import { resolve, join } from 'node:path';
import { pathToFileURL } from 'node:url';

// Supply the actual packaged directory to exercise its bundled Node, driver and Chromium.
const dir = resolve(process.env.DAYMAIL_TEST_BROWSER || '.build/newsletter-packaged');
const { chromium } = await import(pathToFileURL(join(dir,'playwright/driver/package/index.mjs')));
const { automate, browserExecutable, codexDecision } = await import(pathToFileURL(join(dir,'worker.mjs')));
const { publicURL, publicAddress, makeProxy } = await import(pathToFileURL(join(dir,'public-proxy.mjs')));

function checkBrowser(workerDirectory) {
  const result = spawnSync(join(dir,'playwright/driver/node'), [join(workerDirectory,'worker.mjs')], {
    input: JSON.stringify({operation:'checkBrowser'}), encoding:'utf8', timeout:20000
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0);
  return JSON.parse(result.stdout);
}

test('the setup check opens an offline blank page with the packaged helper and returns only its status', () => {
  assert.deepEqual(checkBrowser(dir), {status:'ready'});
});

test('the setup check identifies a missing or damaged automation schema', async t => {
  const temp = await mkdtemp(join(tmpdir(), 'daymail-check-schema-'));
  t.after(() => rm(temp, {recursive:true, force:true}));
  for (const file of ['worker.mjs', 'public-proxy.mjs']) await copyFile(join(dir, file), join(temp, file));
  assert.deepEqual(checkBrowser(temp), {status:'helperMissing'});
  await writeFile(join(temp,'decision.schema.json'), '{}');
  assert.deepEqual(checkBrowser(temp), {status:'helperMissing'});
});

test('rejects private and special-use destinations before opening a tunnel', () => {
  for (const url of ['http://example.org','https://a.internal','https://192.168.1.1','https://[::1]','https://me:password@example.org','https://example.org:555']) {
    assert.equal(publicURL(url),false,url);
  }
  for (const addr of ['0.0.0.0','224.0.0.1','198.19.1.1','10.2.3.4','192.168.55.1','127.0.0.1','169.254.169.254','100.64.5.5']) assert.equal(publicAddress(addr),false,addr);
  assert.equal(publicAddress('8.8.8.8'),true);
});

test('packaged Chromium handles multilingual preferences and sends only bounded controls to the planner', async t => {
  const executablePath = await browserExecutable();
  assert.ok(executablePath, 'The fixture needs the bundled browser or Google Chrome installed in Applications.');
  const browser = await chromium.launch({executablePath,chromiumSandbox:true,headless:true,
    proxy:{server:'http://127.0.0.1:9',bypass:'<-loopback>'}});
  t.after(() => browser.close());
  async function fixture(html, planner) {
    const context = await browser.newContext();
    const page = await context.newPage();
    await context.route('**/*', typeof html === 'function' ? html : route => route.fulfill({contentType:'text/html',body:html}));
    await page.goto('https://publisher.example.org/opt-out?token=SECRET_TOKEN');
    const result = await automate(page,'recipient@example.org',planner);
    await context.close();
    return result;
  }

  const steps = [];
  const page = `<html><meta charset=utf-8><body>
    <h1>Unsubscribe</h1><a href="#prefs" onclick="event.preventDefault();document.querySelector('form').hidden=false;this.remove()">Manage preferences</a>
    <form hidden onsubmit="event.preventDefault(); if(!this.alerts.checked) throw Error(); document.body.innerHTML='<h1>Sie wurden erfolgreich abgemeldet.</h1>'">
    <h2>Newsletter-Einstellungen</h2><label><input name="recipient" required type="email">recipient@example.org</label>
    <label><input name="all" required type="checkbox">Von allen Marketing-E-Mails abmelden</label>
    <label><input name="alerts" type="checkbox" checked>Security alerts</label>
    <button>Änderungen speichern</button></form></body></html>`;
  assert.deepEqual(await fixture(page, async offered => {
    assert.doesNotMatch(JSON.stringify(offered), /recipient@example|SECRET|alerts|https|Security/);
    const priorities = ['preferences','recipient','allMarketingOptOut','save'];
    const choice = priorities.map(kind => offered.find(el => el.kind === kind)).find(Boolean);
    steps.push(choice.kind);
    return choice.id;
  }), {status:'confirmed',allMarketing:true});
  assert.deepEqual(steps, ['preferences','recipient','allMarketingOptOut','save']);

  const noPlanner = () => { throw new Error('Unexpected cloud decision'); };
  assert.deepEqual(await fixture('<h1>You are already unsubscribed.</h1>', noPlanner),{status:'confirmed',allMarketing:false});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><input type=password><button>Unsubscribe</button>',noPlanner), {status:'needsUser'});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><p>We have sent you a confirmation email</p>',noPlanner),{status:'requested'});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><button onclick="document.body.innerText=\'Thank you\'">Unsubscribe</button>',async controls => controls[0].id),{status:'needsUser'});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><p>You are unsubscribed if you press the control below.</p><blockquote>You are already unsubscribed.</blockquote>', noPlanner),{status:'needsUser'});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><label><input type="checkbox">Unsubscribe from all emails</label>', noPlanner),{status:'needsUser'});
  assert.deepEqual(await fixture('<h1>Unsubscribe</h1><button>Continue</button>', async controls => controls[0].id),{status:'needsUser'});

  async function savedSettings(serverProtectsAlerts) {
    let saved = false;
    const route = async route => {
      if (route.request().method() === 'POST') {
        saved = true;
        await route.fulfill({contentType:'text/plain',body:'Saved'}); return;
      }
      const html = `<h1>Email preferences</h1>
        <label><input id="promo" type="checkbox" ${saved ? '' : 'checked'}>Weekly marketing newsletter</label>
        <label><input type="checkbox" ${!saved || serverProtectsAlerts ? 'checked' : ''}>Order notifications</label>
        <button onclick="fetch('/preferences',{method:'POST'})">Save changes</button>`;
      await route.fulfill({contentType:'text/html',body:html});
    };
    return fixture(route, async offered => offered[0].id);
  }
  assert.deepEqual(await savedSettings(true),{status:'confirmed',allMarketing:false});
  assert.deepEqual(await savedSettings(false),{status:'needsUser'});
});

test('a distribution build finds the separate Chrome installation and detects a missing browser', async t => {
  const temp = await mkdtemp(join(tmpdir(), 'daymail-browser-path-'));
  t.after(() => rm(temp, {recursive:true, force:true}));
  const chrome = join(temp, 'Chrome');
  assert.equal(await browserExecutable(temp, chrome), null);
  await writeFile(chrome, '', {mode:0o755});
  assert.equal(await browserExecutable(temp, chrome), chrome);
});


test('the CLI process receives only semantic controls and runs without shell tools or inherited config', async t => {
  const temp = await mkdtemp(join(tmpdir(),'daymail-test-cli-'));
  t.after(() => rm(temp,{recursive:true,force:true}));
  const cli = join(temp,'synthetic-codex');
  await writeFile(cli, `#!/usr/bin/env node
const args=process.argv.slice(2);
if (!['--ephemeral','--ignore-user-config','--output-schema','--sandbox','read-only','shell_tool'].every(flag=>args.includes(flag))) process.exit(2);
let data='';process.stdin.on('data',chunk=>data+=chunk);process.stdin.on('end',()=>{
  const controls=JSON.parse(data.slice(data.lastIndexOf('available: ')+11));
  if(controls.some(c=>Object.keys(c).sort().join(',')!=='id,kind')) process.exit(3);
  console.log(JSON.stringify({control:controls.find(c=>c.kind==='allMarketing').id}));
});
`,{mode:0o700});
  assert.equal(await codexDecision(cli,temp,[{id:0,kind:'unsubscribe'},{id:1,kind:'allMarketing'}]),1);
});


test('the browser proxy denies loopback tunnels and plaintext requests', async t => {
  const proxy = await makeProxy();
  t.after(() => proxy.close());
  async function send(request) {
    return new Promise((resolve,reject) => {
      const sock = net.connect(Number(new URL(proxy.server).port),'127.0.0.1');
      let reply = '';
      sock.on('data', chunk => { reply += chunk; });
      sock.on('connect', () => sock.write(request + '\r\nConnection: close\r\n\r\n'));
      sock.on('end', () => resolve(reply));
      sock.on('error',reject);
    });
  }
  assert.equal(await send('CONNECT 127.0.0.1:443 HTTP/1.1\r\nHost: 127.0.0.1:443'), '');
  assert.match(await send('GET http://example.org/ HTTP/1.1\r\nHost: example.org'), /403/);
});
