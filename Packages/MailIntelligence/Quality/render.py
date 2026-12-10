"""Render the local model's fixture report. Run from any working directory."""
import html
import json
import sys
from pathlib import Path
from statistics import median

root = Path(__file__).resolve().parent
corpus = sys.argv[1] if len(sys.argv) > 1 else 'held-out-receipts'
if corpus not in {'held-out-v1', 'held-out-v2', 'held-out-receipts'}:
    raise SystemExit('Specify held-out-v1, held-out-v2 or held-out-receipts.')
report = json.loads((root / f'{corpus}.json').read_text())
method = ('The initial run included 23 near-instant Review results during concurrent builds under memory pressure. Its eligible decisions still missed the filing and critical-mail targets.' if corpus == 'held-out-v1' else 'An independent contributor authored this corpus without seeing the local routing rules. The policy was frozen before the evaluation.')

def esc(value):
    return html.escape(str(value))

rows = []
for row in report['predictions']:
    disposition = ('Eligible' if row['eligible'] else 'Review' if row['review'] else 'Retained')
    rows.append('<tr>' + ''.join('<td>' + esc(value) + '</td>' for value in (
        row['id'], row['language'], 'Yes' if row['critical'] else '', ', '.join(row['acceptable']),
        row['category'], row['risk'], disposition, f"{row['seconds']:.1f} s")) + '</tr>')

if corpus == 'held-out-receipts':
    method += ' The prespecified coverage condition also required at least two eligible receipts in each language. Of three eligible messages, two were German and one was English. All three were correct, but the English sample was one short. AI-selected folders require review in this release. Owners can still choose the destination of an exact sender and subject filter.'
title = 'Bilingual local model evaluation'
status = 'Passed' if report['passed'] else 'Below the release threshold'
page = f'''<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title><style>
:root{{color-scheme:light dark;font:16px/1.5 system-ui,sans-serif}}main{{max-width:68rem;margin:3rem auto;padding:0 1.5rem}}table{{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}}td,th{{text-align:left;padding:.4rem;border-bottom:1px solid GrayText}}.table{{overflow:auto}}code{{overflow-wrap:anywhere}}
</style><main><h1>{title}</h1><p>{status}. {report['correctEligible']} of {report['eligible']} eligible messages matched a labeled category ({report['precision']:.1%} precision). {report['hiddenCritical']} of {report['critical']} critical messages were eligible for automatic filing. {report['attentionMisses']} critical messages lacked an attention or review signal.</p>
<p>The fixed corpus contains {report['count']} synthetic messages in English and German. The local policy allowed {report['coverage']:.1%} of messages to reach filing-rule matching and sent {report['reviews']} to review. The M2 Pro Mac mini completed inference in {report['seconds']:.1f} seconds, with a median of {median(r['seconds'] for r in report['predictions']):.1f} seconds per message. The test used the four-bit Qwen3 4B Instruct model revision <code>{esc(report['modelRevision'])}</code>.</p>
<p>{method}</p>
<p>Release requires at least 99% observed precision and zero missed critical messages. Synthetic examples measure category decisions before any account-specific rule. Real mailbox precision, redaction recall and provider behavior require separate validation. The app also requires account opt-in and an approved exact-sender rule. Personal corrections can veto automation.</p>
<p><a href="{corpus}.json">Machine-readable results</a> · <a href="../Tests/MailIntelligenceTests/Fixtures/{corpus}.tsv">Labeled fixtures</a></p>
<div class="table"><table><thead><tr>{''.join('<th scope="col">'+esc(c)+'</th>' for c in ['Case','Language','Critical','Expected','Predicted','Risk','Policy','Inference'])}</tr></thead><tbody>{''.join(rows)}</tbody></table></div></main></html>'''
(root / f'{corpus}.html').write_text(page, encoding='utf-8')
