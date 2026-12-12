export async function boundedText(stream, maximum) {
  if (!stream) return '';
  const reader = stream.getReader(); const chunks = []; let size = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read(); if (done) break;
      size += value.length; if (size > maximum) throw new Error('BODY_TOO_LARGE');
      chunks.push(value);
    }
  } catch (error) { await reader.cancel().catch(() => {}); throw error; }
  const bytes = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
  return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
}

// Each provider receives only its own credential and the caller's projected input.
export async function requestStructuredText(provider, apiKey, fetcher, {model, instructions, input, name, schema, maxTokens, maxText}) {
  const deepSeek = provider === 'deepseek';
  if (!deepSeek && provider !== 'openai') throw new Error('AI_UNAVAILABLE');
  if (!apiKey?.trim()) throw new Error('AI_UNAVAILABLE');
  const format = { type: 'json_schema', name, schema };
  const response = await fetcher(deepSeek ? 'https://api.deepseek.com/responses' : 'https://api.openai.com/v1/responses', {
    method: 'POST', redirect: 'error', signal: AbortSignal.timeout(20000),
    headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      model, instructions, input: JSON.stringify(input), store: false, max_output_tokens: maxTokens,
      text: { format: deepSeek ? format : { ...format, strict: true } },
      ...(deepSeek ? { reasoning: { effort: 'none' }, safety_check: { level: 'high' } } : {}),
    }),
  });
  if (!response.ok) {
    if (deepSeek && response.status === 400) {
      try {
        const body = JSON.parse(await boundedText(response.body, 4096));
        const message = body?.error?.message;
        if (typeof message === 'string' && /^Content Exists Risk(?: \(request_id: [\w-]{1,128}\))?$/.test(message)) return null;
      } catch { /* A malformed or oversized error is a provider failure. */ }
    } else {
      await response.body?.cancel();
    }
    throw new Error('AI_PROVIDER_FAILED');
  }
  const body = JSON.parse(await boundedText(response.body, 64000));
  if (deepSeek && body.status === 'incomplete' && body.incomplete_details?.reason === 'content_filter') return null;
  if (body.status !== 'completed' || !Array.isArray(body.output)) throw new Error('AI_OUTPUT_INCOMPLETE');
  const content = body.output.filter(item => item.type === 'message').flatMap(item => item.content ?? []);
  if (content.some(item => item.type === 'refusal')) return null;
  const texts = content.filter(item => item.type === 'output_text');
  if (texts.length !== 1 || typeof texts[0].text !== 'string' || texts[0].text.length > maxText) throw new Error('AI_OUTPUT_INVALID');
  return texts[0].text;
}
