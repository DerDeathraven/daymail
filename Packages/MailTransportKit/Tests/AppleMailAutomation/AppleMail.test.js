'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {dispatch, safeCode} = require('../../Sources/MailTransportKit/Resources/AppleMail.js');

function matches(item, filter) {
    if (filter._or) return filter._or.some(one => matches(item, one));
    if (filter._and) return filter._and.every(one => matches(item, one));
    return Object.entries(filter).every(([key, value]) => {
        const actual = item[key]();
        if (!value || typeof value !== 'object') return actual === value;
        if ('_greaterThanEquals' in value) return actual >= value._greaterThanEquals;
        if ('_lessThanEquals' in value) return actual <= value._lessThanEquals;
        return actual.toLowerCase().includes(value._contains.toLowerCase());
    });
}

function collection(source, add) {
    const properties = {
        byId: id => source().find(item => item.id() === id),
        byName: name => source().find(item => item.name() === name),
        whose: filter => collection(() => source().filter(item => matches(item, filter))),
        push: add
    };
    return new Proxy(() => source(), {get: (_, key) => {
        if (key === 'length') return source().length;
        if (/^\d+$/.test(String(key))) return source()[key];
        return properties[key] || (() => source().map(item => item[key]()));
    }});
}

function attachmentCollection(source, add) {
    return new Proxy(collection(source, add), {apply() {
        if (!source().length) return null;
        throw Error('Mail cannot materialize the inline attachment list');
    }});
}

function fixture() {
    const accounts = [];
    let created, count = 0;
    function mailbox(name, account) {
        const boxes = [], messages = [];
        return {name: () => name, account: () => account, boxes, messagesList: messages,
            mailboxes: collection(() => boxes, newBox => boxes.push(mailbox(newBox.name, account))),
            messages: collection(() => messages)};
    }
    function account(id, names, aliases) {
        const boxes = [];
        const item = {id: () => id, name: () => 'Account ' + id, enabled: () => true,
            emailAddresses: () => aliases, boxes,
            mailboxes: collection(() => boxes, b => boxes.push(mailbox(b.name, item)))};
        boxes.push(...names.map(name => mailbox(name, item)));
        accounts.push(item);
        return item;
    }
    function message(uid, messageID, subject, body) {
        let read = false, flagged = false;
        const item = {id: () => uid, subject: () => subject, sender: () => 'A <a@example.org>',
            dateReceived: () => new Date('2026-03-08T11:05:00Z'), messageId: () => messageID,
            messageSize: () => 512, allHeaders: () => '', content: () => body, source: () => subject + '\r\n\r\n' + body,
            toRecipients: collection(() => []), ccRecipients: collection(() => []),
            bccRecipients: collection(() => []), mailAttachments: collection(() => []), replyTo: () => ''};
        Object.defineProperty(item, 'readStatus', {get: () => () => read, set: v => {read = v;}});
        Object.defineProperty(item, 'flaggedStatus', {get: () => () => flagged, set: v => {flagged = v;}});
        return item;
    }
    const mail = {accounts: collection(() => accounts), inbox: () => ({name: () => 'Boîte de réception'}),
        Mailbox: fields => fields, move: (msg, {to}) => {
            const boxes = accounts.flatMap(a => a.boxes);
            const source = boxes.find(b => b.messagesList.includes(msg));
            source.messagesList.splice(source.messagesList.indexOf(msg), 1);
            to.messagesList.push(msg);
        },
        ToRecipient: recipient, CcRecipient: recipient, BccRecipient: recipient,
        Attachment: attachment => attachment,
        OutgoingMessage: data => {
            const item = {sender: () => data.sender, close() {this.closed = true;}};
            const files = [];
            item.attachments = attachmentCollection(() => files, file => files.push(file));
            for (const kind of ['toRecipients', 'ccRecipients', 'bccRecipients']) {
                const recipients = [];
                item[kind] = collection(() => recipients, obj => recipients.push(obj));
            }
            return item;
        },
        outgoingMessages: {push: msg => {created = msg;}}, send: () => {count++; return true;}};
    function recipient(properties) { return {address: () => properties.address}; }
    const a = account('A', ['Boîte de réception', 'Archive', 'Sent', 'parent'], ['a@example.org', 'alias@example.org']);
    const b = account('B', ['INBOX', 'Archive'], ['b@example.org']);
    a.boxes[3].boxes.push(mailbox('x/y%z', a));
    const aMsg = message(42, '<receipt@example.org>', 'Invoice', 'full text');
    a.boxes[0].messagesList.push(aMsg);
    b.boxes[0].messagesList.push(message(42, 'other@example.org', 'Other account', 'private'));
    const req = (op, params = {}) => dispatch({op, accountID: 'A', folder: 'INBOX', ...params}, mail);
    const expected = {subject: 'Invoice', sender: 'A <a@example.org>',
        timestamp: aMsg.dateReceived().getTime()/1000, messageID: 'receipt@example.org'};
    return {account, a, b, mail, req, expected, aMsg, created: () => created, sent: () => count};
}

function throwsCode(action, code) {
    assert.throws(action, error => safeCode(error) === code);
}

test('discovery returns only identities and folder paths retain hierarchy and language', () => {
    const {mail, req, b} = fixture();
    b.enabled = () => false;
    assert.deepEqual(dispatch({op: 'accounts'}, mail), [{id:'A', name:'Account A', addresses:['a@example.org','alias@example.org']}]);
    assert.deepEqual(req('folders').map(f => [f.name, f.role]), [
        ['INBOX','inbox'], ['Archive',undefined], ['Sent','sent'], ['parent',undefined], ['parent/x%2Fy%25z',undefined]]);
    assert.deepEqual(req('inventory', {folder:'parent/x%2Fy%25z'}), []);
    throwsCode(() => req('inventory', {accountID:'B'}), 'account');
});

test('a provider folder can be listed and read even when Mail cannot address it by name', () => {
    const {a, aMsg, req} = fixture();
    const parent = a.boxes[3];
    parent.boxes[0].messagesList.push(aMsg);
    for (const owner of [a, parent]) {
        const listed = owner.mailboxes;
        owner.mailboxes = new Proxy(listed, {get(target, key) {
            if (key === 'byName') return () => { throw {errorNumber: -1728}; };
            return target[key];
        }});
    }
    const folder = 'parent/x%2Fy%25z';
    assert.deepEqual(req('inventory', {folder}), [42]);
    assert.equal(req('fetch', {folder, uids: [42]})[0].subject, 'Invoice');
    assert.deepEqual(req('inventory', {folder: 'Sent'}), []);
    parent.boxes.push(parent.boxes[0]);
    throwsCode(() => req('inventory', {folder}), 'mailbox');
});

test('only a confirmed empty folder can recover from a missing bulk ID property', () => {
    const {a, aMsg, req} = fixture();
    const box = a.boxes[1];
    let number = -1728, count;
    box.messages = new Proxy(box.messages, {get(target, key) {
        if (key === 'id') return () => { throw {errorNumber: number}; };
        if (key === 'length' && count !== undefined) return count;
        return target[key];
    }});
    const inventory = () => req('inventory', {folder: 'Archive'});
    assert.deepEqual(inventory(), []);
    number = -1743;
    throwsCode(inventory, 'denied');
    number = -600;
    throwsCode(inventory, 'unavailable');
    number = -1728;
    box.messagesList.push(aMsg);
    throwsCode(inventory, 'missing');
    count = 0;
    throwsCode(inventory, 'stale');
});

test('a change in folder order cannot redirect an operation to a different mailbox', () => {
    const {a, req, expected} = fixture();
    a.mailboxes = new Proxy(a.mailboxes, {apply(target) { return target().slice().reverse(); }});
    throwsCode(() => req('setFlags', {uid: 42, expected, read: true}), 'mailbox');
});

test('header and source fetch, search and Message-ID lookups stay in the selected account', () => {
    const {req, aMsg} = fixture();
    aMsg.allHeaders = () => 'References: <one@test.org>\r\n <two@test.org>\r\n' +
        'In-Reply-To: <two@test.org> <three@test.org>\r\nX-Private: hidden\r\n\r\nReferences: <body@test.org>';
    assert.deepEqual(req('inventory'), [42]);
    const header = req('fetch', {uids:[42]})[0];
    assert.equal(header.subject, 'Invoice'); assert.equal(header.source, undefined);
    assert.deepEqual(header.references, ['<one@test.org>', '<two@test.org>', '<three@test.org>']);
    assert.ok(!JSON.stringify(header).includes('hidden'));
    assert.deepEqual(req('fetch', {uids:[13]}), []);
    assert.deepEqual(req('search', {text:'full text'}), [42]);
    assert.deepEqual(req('lookup', {messageID:'receipt@example.org'}), [42]);
    assert.deepEqual(req('search', {text:'Other account'}), []);
    const body = req('fetch',{uids:[42],body:true})[0];
    assert.equal(body.source, aMsg.source());
    aMsg.messageSize = () => 34000000;
    assert.equal(typeof req('fetch',{uids:[42],body:true})[0].bodyIssue, 'string');
    throwsCode(() => req('move',{uid:42,destination:'Archive',expected:header}), 'size');
});

test('Get Mail asks the provider to check the selected active account', () => {
    const {mail, req, a, b} = fixture();
    const checked = [];
    mail.checkForNewMail = ({for: account}) => { checked.push(account.id()); };
    req('inventory');
    assert.deepEqual(checked, []);
    assert.equal(req('checkForNewMail', {accountID: b.id()}), true);
    assert.deepEqual(checked, [b.id()]);
    a.enabled = () => false;
    throwsCode(() => req('checkForNewMail'), 'account');
    assert.deepEqual(checked, [b.id()]);
    mail.checkForNewMail = () => { const error = Error('Denied'); error.errorNumber = -1743; throw error; };
    throwsCode(() => req('checkForNewMail', {accountID: b.id()}), 'denied');
});

test('a bulk header read keeps only requested IDs and limits data for widely separated IDs', () => {
    const {req, a, aMsg} = fixture();
    const box = a.boxes[0];
    let subjectReads = 0;
    for (let id = 100; id < 228; id++) {
        box.messagesList.push(Object.assign(Object.create(aMsg), {
            id: () => id, subject: () => { subjectReads++; return 'Item ' + id; }
        }));
    }
    const recent = req('fetch', {uids: [224, 225, 227, 228]});
    assert.deepEqual(recent.map(row => [row.uid, row.subject]), [[224,'Item 224'],[225,'Item 225'],[227,'Item 227']]);
    assert.equal(subjectReads, 4);
    subjectReads = 0;
    assert.deepEqual(req('fetch', {uids: [100, 227]}).map(row => row.uid), [100, 227]);
    assert.equal(subjectReads, 2);
});

test('discovery tolerates removed accounts and missing address lists, and propagates real failures', () => {
    const {mail, b} = fixture();
    for (const value of [null, undefined, [], 'b@example.org']) {
        b.emailAddresses = () => value;
        assert.deepEqual(dispatch({op: 'accounts'}, mail).map(a => a.id), ['A']);
    }
    const errorAt = number => () => { const error = Error('private details'); error.errorNumber = number; throw error; };
    b.emailAddresses = errorAt(-1728);
    assert.deepEqual(dispatch({op: 'accounts'}, mail).map(a => a.id), ['A']);
    b.emailAddresses = errorAt(-1743);
    throwsCode(() => dispatch({op: 'accounts'}, mail), 'denied');
    b.emailAddresses = errorAt(-600);
    throwsCode(() => dispatch({op: 'accounts'}, mail), 'unavailable');
});

test('flags reject stale and missing identities, move verifies account and destination content', () => {
    const {req, expected, aMsg, b} = fixture();
    for (const key of ['sender','timestamp','subject','messageID']) {
        throwsCode(() => req('setFlags', {uid:42,read:true,expected:{...expected,[key]:null}}), 'stale');
        assert.equal(aMsg.readStatus(), false);
    }
    req('setFlags',{uid:42,read:true,flagged:true,expected});
    assert.equal(aMsg.readStatus(), true); assert.equal(aMsg.flaggedStatus(), true);
    assert.equal(req('move',{uid:42,destination:'Archive',expected}), 42);
    assert.deepEqual(req('inventory'), []);
    assert.deepEqual(req('inventory',{folder:'Archive'}), [42]);
    assert.equal(b.boxes[0].messagesList.length, 1);
    throwsCode(() => req('setFlags',{uid:42,flagged:false,expected}), 'missing');
});

test('ambiguous and interrupted moves never report a verified target', () => {
    const {req, mail, expected, a} = fixture();
    mail.move = (message, {to}) => {
        a.boxes[0].messagesList.length = 0;
        to.messagesList.push(message, message);
    };
    assert.equal(req('move', {uid:42,destination:'Archive',expected}), null);
    const next = fixture();
    next.mail.move = () => {throw new Error('dropped response');};
    throwsCode(() => next.req('move',{uid:42,destination:'Archive',expected}), 'uncertain');
});

test('new folder resolves existing parent and rejects ambiguous or missing paths', () => {
    const {req, a} = fixture();
    assert.equal(req('createFolder', {folder:'parent/Sub'}), true);
    assert.ok(req('folders').some(f => f.name === 'parent/Sub'));
    throwsCode(() => req('createFolder', {folder:'missing/Sub'}), 'mailbox');
    throwsCode(() => req('createFolder', {folder:'parent/sub'}), 'mailbox');
    a.boxes.push(a.boxes[0]);
    throwsCode(() => req('folders'), 'mailbox');
});

test('send uses the selected account and distinguishes lost replies from definite rejection', () => {
    const {req, b, mail, sent} = fixture();
    const draft = {from:'alias@example.org',to:['other@example.net'],cc:[],bcc:['blind@example.net'],
        subject:'Synthetic',text:'Only a fixture',attachmentPaths:[]};
    assert.equal(req('send',{draft}), true);
    assert.equal(sent(),1);
    b.emailAddresses = () => [draft.from];
    throwsCode(() => req('send',{draft}), 'account');
    assert.equal(sent(),1);
    b.emailAddresses = () => ['b@example.org'];
    throwsCode(() => req('send',{draft:{...draft,from:'b@example.org'}}), 'account');
    mail.send = () => {throw Error('dropped');};
    throwsCode(() => req('send',{draft}), 'uncertain');
    mail.send = () => false;
    throwsCode(() => req('send',{draft}), 'rejected');
});

test('native reply verifies its original and sends only the edited draft', () => {
    const {mail, req, expected, aMsg, sent} = fixture();
    let response, source, bodySuffix = ' \r\n\r\n';
    mail.delete = item => item.remove();
    mail.reply = (original, options) => {
        source = original;
        assert.deepEqual(options, {openingWindow: false, replyToAll: false});
        response = {};
        for (const [key, initial] of Object.entries({sender: '', subject: '', content: 'old quotation'})) {
            let value = initial;
            Object.defineProperty(response, key, {get: () => () => key === 'content' ? value + bodySuffix : value,
                set: v => {value = v;}});
        }
        for (const kind of ['toRecipients', 'ccRecipients', 'bccRecipients', 'attachments']) {
            const items = [];
            const add = item => {
                item.remove = () => items.splice(items.indexOf(item), 1);
                items.push(item);
            };
            add({address: () => 'inherited@example.org'});
            response[kind] = kind === 'attachments' ? attachmentCollection(() => items, add) : collection(() => items, add);
        }
        return response;
    };
    const draft = {from:'alias@example.org', to:['edited@example.net'], cc:[], bcc:['copy@example.org'],
        subject:'Edited title', text:'My final reply', attachmentPaths:[]};
    throwsCode(() => req('send', {uid:42, expected:{...expected, subject:'Reused'}, draft}), 'stale');
    assert.equal(source, undefined);
    assert.equal(sent(), 0);
    assert.equal(req('send', {uid:42, expected, draft}), true);
    assert.equal(source, aMsg);
    assert.equal(response.content(), draft.text + bodySuffix);
    assert.equal(response.subject(), draft.subject);
    assert.deepEqual(response.toRecipients.address(), draft.to);
    assert.deepEqual(response.ccRecipients.address(), draft.cc);
    assert.deepEqual(response.bccRecipients.address(), draft.bcc);
    assert.equal(response.attachments.length, 0);
    assert.equal(sent(), 1);
    bodySuffix = '\nUnrequested signature';
    throwsCode(() => req('send', {uid:42, expected, draft}), 'rejected');
    assert.equal(sent(), 1);
});

test('literal filenames and subject text are passed through as data for a synthetic attachment', () => {
    const {mail, req, created} = fixture();
    const path = '/private/fixture/An estimate "with quotes".pdf';
    global.Path = value => ({path: value});
    try {
        const draft = {from: 'a@example.org', to: ['b@example.org'],
            cc: [], bcc: [], subject: "This is 'literal' text", text: '', attachmentPaths: [path]};
        assert.equal(req('send', {draft}), true);
        assert.equal(created().attachments[0].fileName.path, path);
        const original = mail.OutgoingMessage;
        mail.OutgoingMessage = (data) => {
            const item = original(data);
            item.content = {attachments: item.attachments};
            delete item.attachments;
            return item;
        };
        assert.equal(req('send', {draft}), true);
        assert.equal(created().content.attachments[0].fileName.path, path);
    } finally { delete global.Path; }
    mail.accounts = () => { const error = Error('Sensitive server detail'); error.errorNumber = -1743; throw error; };
    throwsCode(() => req('accounts'), 'denied');
});
