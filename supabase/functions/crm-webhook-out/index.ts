// supabase/functions/crm-webhook-out/index.ts
//
// Security 26 (8.12.2026): this used to forward whatever phone/score the
// caller sent to the CRM, with no authentication. Now:
//   - the caller must send a live agent session token (x-agent-token, issued
//     by verify_agent_pin_v2);
//   - the body carries only briefing_id; phone, score, title and signed_at
//     are read from the database (the agent row + that agent's own signed
//     completion on briefing_docs) — nothing client-supplied is forwarded;
//   - the send is logged to crm_webhook_log here (service role), and a
//     second call for an already-delivered signature is not re-sent.
// Deploy with --no-verify-jwt (as before).

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const CRM_URL = 'https://crm.azriasolutions.com/api/webhooks/briefing-signed';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-agent-token',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

// briefing_docs.completions is stored as a JSON string inside jsonb.
function parseCompletions(v: unknown): Record<string, any> {
  if (!v) return {};
  if (typeof v === 'string') { try { const o = JSON.parse(v); return o && typeof o === 'object' ? o : {}; } catch { return {}; } }
  return typeof v === 'object' ? v as Record<string, any> : {};
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return reply({ success: false, error_message: 'method not allowed' }, 405);
  }

  const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);

  // ─── Who: agent session token ───
  const agentToken = req.headers.get('x-agent-token') || '';
  let agentId: number | null = null;
  if (/^[0-9a-f]{64}$/.test(agentToken)) {
    const { data } = await sb.rpc('agent_session_agent_id', { p_token: agentToken });
    agentId = typeof data === 'number' ? data : null;
  }
  if (agentId === null) {
    return reply({ success: false, status_code: null, error_message: 'unauthorized' }, 401);
  }

  // ─── What: a real signed completion of THIS agent ───
  let briefingId: number;
  try {
    const body = await req.json();
    briefingId = Number(body?.briefing_id);
  } catch {
    return reply({ success: false, error_message: 'invalid JSON' }, 400);
  }
  if (!Number.isInteger(briefingId) || briefingId <= 0) {
    return reply({ success: false, error_message: 'missing briefing_id' }, 400);
  }

  const [{ data: agent }, { data: doc }] = await Promise.all([
    sb.from('agents').select('id,name,phone').eq('id', agentId).maybeSingle(),
    sb.from('briefing_docs').select('id,title,completions').eq('id', briefingId).maybeSingle(),
  ]);
  if (!agent || !doc) {
    return reply({ success: false, error_message: 'not found' }, 404);
  }
  const comp = parseCompletions(doc.completions)[String(agentId)];
  if (!comp || !comp.signed_at) {
    return reply({ success: false, error_message: 'briefing not signed by this agent' }, 409);
  }
  const phone = (agent.phone || '').trim();
  if (!phone) {
    return reply({ success: false, error_message: 'agent has no phone' }, 200);
  }

  // Already delivered for this signature? Don't send it again.
  const { data: prior } = await sb.from('crm_webhook_log')
    .select('id').eq('agent_id', agentId).eq('briefing_id', String(briefingId))
    .eq('success', true).gte('sent_at', comp.signed_at).limit(1);
  if (prior && prior.length) {
    return reply({ success: true, status_code: null, error_message: null, duplicate: true });
  }

  const score = typeof comp.score === 'number' ? comp.score : Number(comp.score) || 0;
  let success = false, statusCode: number | null = null, errorMsg: string | null = null;
  try {
    const crmRes = await fetch(CRM_URL, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'x-webhook-token': Deno.env.get('CRM_WEBHOOK_TOKEN') ?? '', // Secret, never in code
      },
      body: JSON.stringify({
        phone,
        briefing_id: briefingId,
        briefing_title: doc.title || '',
        score,
        signed_at: comp.signed_at,
        org: '',
      }),
    });
    statusCode = crmRes.status;
    success = crmRes.ok;
    if (!crmRes.ok) {
      let bodyText = '';
      try { bodyText = await crmRes.text(); } catch (_e) { /* ignore */ }
      errorMsg = `HTTP ${statusCode} — ${bodyText.slice(0, 300)}`;
    }
  } catch (e) {
    errorMsg = 'Edge function error: ' + (e as Error).message;
  }

  try {
    await sb.from('crm_webhook_log').insert({
      agent_id: agentId,
      agent_name: agent.name || '',
      phone,
      briefing_id: String(briefingId),
      briefing_title: doc.title || '',
      score,
      success,
      status_code: statusCode,
      error_message: errorMsg,
    });
  } catch (_e) { /* logging must not change the answer */ }

  return reply({ success, status_code: statusCode, error_message: errorMsg });
});
