// Fixed JXA program for /usr/bin/osascript. All request data arrives as JSON on stdin.
// The account, mailbox and message references are scoped afresh for every operation.
'use strict';

const descriptions = {
    denied: 'Allow Daymail to control Mail in System Settings → Privacy & Security → Automation.',
    account: 'The selected account or sending address is no longer available in Apple Mail.',
    mailbox: 'Apple Mail could not uniquely identify the requested folder.',
    missing: 'The message is no longer in the selected folder.',
    stale: 'The message changed in Apple Mail. Synchronize and try again.',
    unsupported: 'Apple Mail does not support this operation.',
    uncertain: 'Apple Mail may have completed the operation. Check Mail before retrying.',
    rejected: 'Apple Mail did not submit the message. Check the sending account and draft.',
    invalid: 'Daymail could not prepare the requested Apple Mail operation.',
    unavailable: 'Apple Mail is unavailable. Open Mail and check the account.',
    size: 'The message is larger than the local download limit.'
};
const messageLimit = 32 * 1024 * 1024;

function fail(code) {
    const error = new Error(descriptions[code]);
    error.daymailCode = code;
    throw error;
}

function safeCode(error) {
    if (error && error.daymailCode) return error.daymailCode;
    if (error && [-1743, -1744, -10004].includes(Number(error.errorNumber))) return 'denied';
    if (error && Number(error.errorNumber) === -1728) return 'missing';
    return 'unavailable';
}

function checkedUID(value) {
    if (!Number.isInteger(value) || value <= 0 || value > 4294967295) fail('stale');
    return value;
}

function ids(collection) {
    return collection.id().map(checkedUID);
}

function inventory(box) {
    try { return ids(box.messages); }
    catch (error) {
        // Some empty mailboxes reject the bulk id property. An empty inventory
        // authorizes local deletion, so confirm it with an independent query.
        if (safeCode(error) !== 'missing' || box.messages.length !== 0) throw error;
        const found = ids(box.messages.whose({id: {_greaterThanEquals: 1}}));
        if (found.length || box.messages.length !== 0) fail('stale');
        return [];
    }
}

function activeAccount(mail, id) {
    if (typeof id !== 'string' || !id) fail('account');
    const matches = mail.accounts().filter(account => {
        try { return account.id() === id && account.enabled(); }
        catch (error) { if (safeCode(error) === 'missing') return false; throw error; }
    });
    if (matches.length !== 1) fail('account');
    return matches[0];
}

function addresses(account) {
    const raw = account.emailAddresses();
    return Array.isArray(raw) ? raw.filter(value => typeof value === 'string' && value.includes('@')) : [];
}

function listAccounts(mail) {
    const accounts = [];
    for (const account of mail.accounts()) {
        try {
            if (!account.enabled()) continue;
            const id = account.id();
            const aliases = addresses(account);
            if (id && aliases.length) accounts.push({id: id, name: account.name(), addresses: aliases});
        } catch (error) {
            // Internet Accounts may remove a listed record during these events.
            if (safeCode(error) !== 'missing') throw error;
        }
    }
    return accounts;
}

// Preserve Mail's folder components, including names with a literal slash or percent.
function encodePart(name) {
    if (typeof name !== 'string' || !name || /[\u0000-\u001f]/.test(name)) fail('mailbox');
    return name.replace(/%/g, '%25').replace(/\//g, '%2F');
}

function decodePart(name) {
    const result = name.replace(/%2F/g, '/').replace(/%25/g, '%');
    if (encodePart(result) !== name) fail('mailbox');
    return result;
}

const roleNames = {
    inbox: ['inbox', 'posteingang'],
    drafts: ['drafts', 'entwürfe'],
    sent: ['sent', 'sent messages', 'sent mail', 'gesendet', 'gesendete elemente'],
    junk: ['junk', 'junk e-mail', 'spam', 'werbung'],
    trash: ['trash', 'deleted messages', 'deleted items', 'papierkorb', 'gelöschte elemente'],
    outbox: ['outbox', 'postausgang'],
    all: ['all mail', 'alle nachrichten']
};
const specialProperties = {inbox: 'inbox', drafts: 'draftsMailbox', sent: 'sentMailbox',
    junk: 'junkMailbox', trash: 'trashMailbox', outbox: 'outbox'};

function specialName(mail, role) {
    try {
        return mail[specialProperties[role]]().name().toLowerCase();
    } catch (error) {
        if (safeCode(error) === 'denied') throw error;
        return '';
    }
}

function inboxName(mail, account, rootNames) {
    // Some Mail versions expose a concrete account mailbox below the unified
    // inbox. Prefer its identity when its leaf can be resolved in this account.
    let concrete = [];
    try {
        const unified = mail.inbox();
        const matchesAccount = box => {
            try { return box.account().id() === account.id(); }
            catch (error) { if (safeCode(error) === 'denied') throw error; return false; }
        };
        const children = matchesAccount(unified) ? [unified] : unified.mailboxes().filter(matchesAccount);
        concrete = children.map(box => box.name()).filter(name => rootNames.includes(name));
    } catch (error) {
        if (safeCode(error) === 'denied') throw error;
    }
    if (concrete.length > 1) fail('mailbox');
    if (concrete.length === 1) return concrete[0];
    // IMAP's INBOX often keeps its protocol name even when Mail displays a translation.
    const wire = rootNames.filter(name => name.toLowerCase() === 'inbox');
    if (wire.length === 1) return wire[0];
    const localized = specialName(mail, 'inbox');
    const matches = rootNames.filter(name => name.toLowerCase() === localized ||
        roleNames.inbox.includes(name.toLowerCase()));
    if (matches.length > 1 || wire.length > 1) fail('mailbox');
    return matches[0];
}

function child(parent, name) {
    // Mail can list a folder but reject its byName specifier with -1728.
    // Use the listed reference and recheck it in case the collection changed.
    const names = parent.mailboxes.name();
    const index = names.indexOf(name);
    if (index < 0 || index !== names.lastIndexOf(name)) fail('mailbox');
    const box = parent.mailboxes()[index];
    if (!box || box.name() !== name) fail('mailbox');
    return box;
}

function resolveFolder(mail, account, path) {
    if (typeof path !== 'string' || !path) fail('mailbox');
    const parts = path.split('/').map(decodePart);
    if (parts[0] === 'INBOX') {
        parts[0] = inboxName(mail, account, account.mailboxes.name());
        if (!parts[0]) fail('mailbox');
    }
    const box = parts.reduce(child, account);
    if (box.account().id() !== account.id()) fail('mailbox');
    return box;
}

function folderList(mail, account) {
    const folders = [];
    const seen = new Set();
    const rootNames = account.mailboxes.name();
    const inbox = inboxName(mail, account, rootNames);
    const localized = {};
    for (const role of Object.keys(specialProperties)) localized[role] = specialName(mail, role);
    function walk(parent, prefix, depth) {
        if (depth > 64 || folders.length >= 10000) fail('mailbox');
        for (const box of parent.mailboxes()) {
            const name = box.name();
            const isInbox = !prefix && name === inbox;
            const path = prefix + (isInbox ? 'INBOX' : encodePart(name));
            if (seen.has(path) || box.account().id() !== account.id()) fail('mailbox');
            seen.add(path);
            const lower = name.toLowerCase();
            const role = isInbox ? 'inbox' : Object.keys(roleNames).find(key => key !== 'inbox' &&
                (localized[key] === lower || roleNames[key].includes(lower)));
            folders.push(role ? {name: path, role: role} : {name: path});
            walk(box, path + '/', depth + 1);
        }
    }
    walk(account, '', 0);
    return folders;
}

function normalizedID(value) {
    return typeof value === 'string' ? value.trim().replace(/^<([^<>]+)>$/, '$1') : '';
}

function lookup(box, messageID) {
    const id = normalizedID(messageID);
    if (!id) return [];
    return ids(box.messages.whose({_or: [{messageId: id}, {messageId: '<' + id + '>'}]}));
}

function metadata(message) {
    const unix = message.dateReceived().getTime() / 1000;
    if (!Number.isFinite(unix)) fail('stale');
    return {uid: checkedUID(message.id()), subject: message.subject() || '', sender: message.sender() || '',
        timestamp: unix, messageID: normalizedID(message.messageId()) || null,
        read: message.readStatus(), flagged: message.flaggedStatus()};
}

function sameIdentity(row, expected) {
    return !!expected && !!normalizedID(expected.messageID) &&
        normalizedID(row.messageID) === normalizedID(expected.messageID) &&
        row.subject === expected.subject && row.sender === expected.sender &&
        Math.floor(row.timestamp) === Math.floor(expected.timestamp);
}

function getMessage(box, uid) {
    checkedUID(uid);
    if (ids(box.messages.whose({id: uid})).length !== 1) fail('missing');
    return box.messages.byId(uid);
}

// Keep only reply IDs in the header-sync response. A folded line belongs to its preceding field.
function replyReferences(headers) {
    if (typeof headers !== 'string') return [];
    const fields = headers.replace(/\r\n?/g, '\n').split('\n\n', 1)[0].replace(/\n[ \t]+/g, ' ');
    const references = [], parents = [];
    for (const line of fields.split('\n')) {
        const field = /^(references|in-reply-to):[ \t]*(.*)$/i.exec(line);
        if (!field) continue;
        const result = field[1].toLowerCase() === 'references' ? references : parents;
        for (const id of field[2].match(/<[^<>\s@]+@[^<>\s@]+>/g) || []) {
            if (id.length <= 998) result.push(id);
        }
    }
    const ids = [...new Set(references.concat(parents))];
    if (!ids.length) return [];
    // Keep the root and nearest ancestors within the bulk-response budget.
    let remaining = 16384 - ids[0].length;
    const recent = [];
    for (let i = ids.length - 1; i > 0 && recent.length < 255; i--) {
        if (ids[i].length > remaining) break;
        recent.push(ids[i]);
        remaining -= ids[i].length;
    }
    return [ids[0], ...recent.reverse()];
}

// Read one column per Apple event instead of one event per header per message.
function fetchHeaders(box, wanted) {
    if (!wanted.length) return [];
    // Mail reevaluates the predicate for every column. Two bounds are considerably
    // cheaper than comparing every row in a large mailbox with every requested ID.
    const requested = new Set(wanted);
    const range = {_and: [{id: {_greaterThanEquals: Math.min(...wanted)}},
                          {id: {_lessThanEquals: Math.max(...wanted)}}]};
    let messages = box.messages.whose(wanted.length === 1 ? {id: wanted[0]} : range);
    let before = ids(messages);
    if (before.length > 2 * requested.size) {
        // A sparse request might span the whole mailbox. Bound the header data transferred.
        messages = box.messages.whose({_or: wanted.map(id => ({id: id}))});
        before = ids(messages);
    }
    if (!before.length) return [];
    const subjects = messages.subject(), senders = messages.sender(), dates = messages.dateReceived();
    const messageIDs = messages.messageId();
    let headers;
    try { headers = messages.allHeaders(); }
    catch (error) {
        // A partially downloaded mailbox can still supply usable envelopes.
        if (safeCode(error) === 'denied') throw error;
        headers = before.map(() => '');
    }
    const read = messages.readStatus(), flagged = messages.flaggedStatus();
    const after = ids(messages);
    if (before.length !== after.length || before.some((n, i) => after[i] !== n) ||
        [subjects, senders, dates, messageIDs, headers, read, flagged].some(values => values.length !== before.length)) fail('stale');
    const rows = [];
    before.forEach((uid, i) => {
        if (!requested.has(uid)) return;
        const timestamp = dates[i].getTime() / 1000;
        if (!Number.isFinite(timestamp)) fail('stale');
        rows.push({uid: uid, subject: subjects[i] || '', sender: senders[i] || '', timestamp: timestamp,
            messageID: normalizedID(messageIDs[i]) || null, references: replyReferences(headers[i]),
            read: read[i], flagged: flagged[i],
            to: [], cc: [], bcc: [], replyTo: []});
    });
    return rows;
}

function fetch(box, request) {
    if (!Array.isArray(request.uids) || request.uids.length > 512) fail('invalid');
    const wanted = request.uids.map(checkedUID);
    if (!request.body) return fetchHeaders(box, wanted);
    if (wanted.length !== 1) fail('invalid');
    const message = getMessage(box, wanted[0]);
    const row = metadata(message);
    row.to = message.toRecipients.address();
    row.cc = message.ccRecipients.address();
    row.bcc = message.bccRecipients.address();
    const reply = message.replyTo();
    row.replyTo = reply ? [reply] : [];
    if (message.messageSize() > messageLimit) {
        row.bodyIssue = descriptions.size;
    } else {
        const source = message.source();
        if (typeof source === 'string' && source.length > 0 && source.length <= messageLimit) {
            row.source = source;
            if (source.includes('\ufffd') || message.mailAttachments.downloaded().includes(false))
                row.bodyIssue = 'Apple Mail has incomplete or undecodable message data.';
        } else {
            row.bodyIssue = 'Apple Mail could not supply the complete message source.';
            row.content = String(message.content() || '').slice(0, 100000);
        }
    }
    const latest = metadata(message);
    if (row.uid !== latest.uid || row.messageID !== latest.messageID ||
        row.sender !== latest.sender || row.timestamp !== latest.timestamp || row.subject !== latest.subject) fail('stale');
    return [row];
}

function verifyMessage(box, request) {
    const message = getMessage(box, request.uid);
    if (!sameIdentity(metadata(message), request.expected)) fail('stale');
    return message;
}

function move(mail, account, box, request) {
    if (request.folder === request.destination) fail('mailbox');
    const destination = resolveFolder(mail, account, request.destination);
    const message = verifyMessage(box, request);
    const before = new Set(lookup(destination, request.expected.messageID));
    if (message.messageSize() > messageLimit) fail('size');
    const source = message.source();
    if (typeof source !== 'string' || !source.length || source.length > messageLimit) fail('stale');
    verifyMessage(box, request);
    try {
        mail.move(message, {to: destination});
        if (ids(box.messages.whose({id: request.uid})).length) return null;
        const added = lookup(destination, request.expected.messageID).filter(uid => !before.has(uid));
        if (added.length !== 1) return null;
        const result = getMessage(destination, added[0]);
        return sameIdentity(metadata(result), request.expected) && result.messageSize() <= messageLimit &&
            result.source() === source ? added[0] : null;
    } catch (_) {
        // The move may already have reached the server. Leave reconciliation to Daymail.
        fail('uncertain');
    }
}

function email(value) {
    if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) fail('rejected');
    const bracket = value.match(/^[^<>]*<([^<>]+)>$/);
    const address = (bracket ? bracket[1] : value).trim().toLowerCase();
    if (!/^[^\s<>,;@]+@[^\s<>,;@]+$/.test(address)) fail('rejected');
    return address;
}

function send(mail, account, request) {
    const draft = request.draft;
    if (!draft || typeof draft.subject !== 'string' || /[\r\n]/.test(draft.subject) ||
        typeof draft.text !== 'string' || !Array.isArray(draft.attachmentPaths)) fail('rejected');
    const from = email(draft.from);
    function validateOwner() {
        const owners = listAccounts(mail).filter(a => a.addresses.some(address => email(address) === from));
        if (owners.length !== 1 || owners[0].id !== request.accountID || !account.enabled()) fail('account');
    }
    validateOwner();
    const groups = [['to', 'toRecipients', 'ToRecipient'], ['cc', 'ccRecipients', 'CcRecipient'],
        ['bcc', 'bccRecipients', 'BccRecipient']];
    const count = groups.reduce((n, [key]) => n + (Array.isArray(draft[key]) ? draft[key].length : 0), 0);
    if (!count || groups.some(([key]) => !Array.isArray(draft[key]))) fail('rejected');
    groups.forEach(([key]) => draft[key].forEach(email));
    if (draft.attachmentPaths.some(path => typeof path !== 'string' || !path.startsWith('/') || path.includes('\0'))) fail('rejected');
    const original = request.expected ? verifyMessage(resolveFolder(mail, account, request.folder), request) : null;
    let message;
    try {
        if (original) {
            message = mail.reply(original, {openingWindow: false, replyToAll: false});
            message.sender = draft.from;
            message.subject = draft.subject;
            message.content = draft.text;
            // Mail's rich text editor can append a space or paragraph break on readback.
            const plainBody = text => text.replace(/\r\n?/g, '\n').replace(/[ \t\n]+$/, '');
            const body = message.content();
            if (message.subject() !== draft.subject || typeof body !== 'string' ||
                plainBody(body) !== plainBody(draft.text)) fail('rejected');
        } else {
            message = mail.OutgoingMessage({subject: draft.subject, content: draft.text, sender: draft.from, visible: false});
            mail.outgoingMessages.push(message);
        }
        for (const [key, property, type] of groups) {
            const expected = draft[key].map(email).sort();
            if (original) {
                if (JSON.stringify(message[property].address().map(email).sort()) === JSON.stringify(expected)) continue;
                for (const recipient of message[property]().reverse()) mail.delete(recipient);
            }
            for (const value of draft[key]) message[property].push(mail[type]({address: value}));
            const actual = message[property].address().map(email).sort();
            if (JSON.stringify(actual) !== JSON.stringify(expected)) fail('rejected');
        }
        if (original || draft.attachmentPaths.length) {
            // Depending on Mail's dictionary bridge, rich text attachments are
            // addressed through its default contents or through content explicitly.
            function attachmentCount(collection) {
                const count = collection.length;
                if (!Number.isSafeInteger(count) || count < 0) fail('rejected');
                return count;
            }
            let attachments, count;
            try {
                attachments = message.content.attachments;
                count = attachmentCount(attachments);
            }
            catch (error) {
                if (safeCode(error) === 'denied') throw error;
                attachments = message.attachments;
                count = attachmentCount(attachments);
            }
            // JXA can count and index Mail's inline attachments even when getting
            // the entire collection returns null (empty) or raises an Apple event error.
            if (original && count > 0) {
                for (let i = count - 1; i >= 0; i--) mail.delete(attachments[i]);
                if (attachmentCount(attachments) !== 0) fail('rejected');
            }
            for (const path of draft.attachmentPaths) attachments.push(mail.Attachment({fileName: Path(path)}));
            if (attachmentCount(attachments) !== (original ? 0 : count) + draft.attachmentPaths.length) fail('rejected');
        }
        validateOwner();
        if (email(message.sender()) !== from) fail('account');
    } catch (error) {
        // Dismiss only the draft created here, and only before dispatch.
        if (message) { try { message.close({saving: 'no'}); } catch (_) {} }
        if (safeCode(error) === 'denied' || safeCode(error) === 'account') throw error;
        fail('rejected');
    }
    let accepted;
    try { accepted = mail.send(message); }
    catch (_) { fail('uncertain'); }
    if (accepted !== true) fail(accepted === false ? 'rejected' : 'uncertain');
    return true;
}

function dispatch(request, mail) {
    if (!request || typeof request.op !== 'string') fail('invalid');
    if (request.op === 'accounts') return listAccounts(mail);
    const account = activeAccount(mail, request.accountID);
    if (request.op === 'checkForNewMail') {
        mail.checkForNewMail({for: account});
        return true;
    }
    if (request.op === 'folders') return folderList(mail, account);
    if (request.op === 'send') return send(mail, account, request);
    if (request.op === 'createFolder') {
        const parts = String(request.folder || '').split('/');
        const leaf = decodePart(parts.pop());
        const parent = parts.length ? resolveFolder(mail, account, parts.join('/')) : account;
        if (parent.mailboxes.name().some(name => name.toLowerCase() === leaf.toLowerCase()) ||
            (!parts.length && leaf.toLowerCase() === 'inbox')) fail('mailbox');
        parent.mailboxes.push(mail.Mailbox({name: leaf}));
        child(parent, leaf);
        return true;
    }
    const box = resolveFolder(mail, account, request.folder);
    switch (request.op) {
    case 'inventory': return inventory(box);
    case 'lookup': return lookup(box, request.messageID);
    case 'fetch': return fetch(box, request);
    case 'search':
        if (typeof request.text !== 'string' || !request.text.trim()) return [];
        return ids(box.messages.whose({_or: ['subject', 'sender', 'content'].map(key =>
            ({[key]: {_contains: request.text}}))}));
    case 'setFlags': {
        if (typeof request.read !== 'boolean' && typeof request.flagged !== 'boolean') fail('invalid');
        if (typeof request.read === 'boolean') verifyMessage(box, request).readStatus = request.read;
        if (typeof request.flagged === 'boolean') verifyMessage(box, request).flaggedStatus = request.flagged;
        return true;
    }
    case 'move': return move(mail, account, box, request);
    default: fail('unsupported');
    }
}

function run() {
    try {
        ObjC.import('Foundation');
        const bytes = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
        const string = $.NSString.alloc.initWithDataEncoding(bytes, $.NSUTF8StringEncoding);
        const request = JSON.parse(ObjC.unwrap(string));
        const value = dispatch(request, Application('com.apple.mail'));
        return JSON.stringify({ok: true, value: value});
    } catch (error) {
        const code = error instanceof SyntaxError ? 'invalid' : safeCode(error);
        return JSON.stringify({ok: false, code: code, message: descriptions[code]});
    }
}

// Node's regression tests inject an in-memory Mail scripting model.
if (typeof module !== 'undefined') module.exports = {dispatch, safeCode};
