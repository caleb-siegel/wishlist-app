// Supabase Edge Function: Smart Product Link Metadata Extractor
// Resolves short links/redirects, extracts product title, image, price, and currency
// using JSON-LD (Schema.org Product), OpenGraph, Twitter Cards, Microdata, and retailer fallbacks.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.39.8';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

interface ExtractedMetadata {
  url: string;
  title: string | null;
  imageUrl: string | null;
  approxPrice: number | null;
  currency: string;
}

const TRACKING_PARAMS = new Set([
  'utm_source',
  'utm_medium',
  'utm_campaign',
  'utm_term',
  'utm_content',
  'utm_id',
  'fbclid',
  'gclid',
  'dclid',
  'msclkid',
  'mc_cid',
  'mc_eid',
  'igshid',
  'si',
  'ref',
  'ref_',
  'psc',
  'spLa',
  'dib',
  'dib_tag',
  'qid',
  'sr',
  'keywords',
  'crid',
  'sprefix',
]);

/**
 * Extracts the first valid http/https URL from raw input (handles messy shared text from apps like Amazon).
 */
function extractFirstUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;

  try {
    const direct = new URL(trimmed);
    if (direct.protocol === 'http:' || direct.protocol === 'https:') {
      return direct.toString();
    }
  } catch {
    // Not a bare URL — search within shared text
  }

  const match = trimmed.match(/https?:\/\/[^\s<>"{}|\\^`[\]]+/i);
  if (!match) return null;

  // Strip trailing punctuation often included when copying sentences
  const candidate = match[0].replace(/[),.;!?]+$/, '');
  try {
    const parsed = new URL(candidate);
    if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
      return parsed.toString();
    }
  } catch {
    return null;
  }
  return null;
}

/**
 * Basic SSRF protection: reject private/loopback/link-local hostnames & IPs.
 */
function isSafePublicUrl(urlString: string): boolean {
  try {
    const parsed = new URL(urlString);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return false;
    }

    const host = parsed.hostname.toLowerCase();
    if (
      host === 'localhost' ||
      host === '0.0.0.0' ||
      host === '::1' ||
      host.endsWith('.local') ||
      host.endsWith('.internal')
    ) {
      return false;
    }

    // Block IPv4 private/link-local/loopback ranges
    const ipv4 = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
    if (ipv4) {
      const [a, b] = [Number(ipv4[1]), Number(ipv4[2])];
      if (
        a === 10 ||
        a === 127 ||
        a === 0 ||
        (a === 169 && b === 254) ||
        (a === 172 && b >= 16 && b <= 31) ||
        (a === 192 && b === 168)
      ) {
        return false;
      }
    }

    return true;
  } catch {
    return false;
  }
}

/**
 * Strips noisy analytics/tracking query parameters while preserving product identifiers.
 */
function cleanTrackingParams(urlString: string): string {
  try {
    const parsed = new URL(urlString);
    for (const key of Array.from(parsed.searchParams.keys())) {
      if (TRACKING_PARAMS.has(key) || key.toLowerCase().startsWith('utm_')) {
        parsed.searchParams.delete(key);
      }
    }
    return parsed.toString();
  } catch {
    return urlString;
  }
}

function decodeHtmlEntities(str: string): string {
  return str
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&quot;/gi, '"')
    .replace(/&apos;/gi, "'")
    .replace(/&nbsp;/gi, ' ')
    .replace(/&#x([0-9a-f]+);/gi, (_, hex) => {
      const code = parseInt(hex, 16);
      return Number.isNaN(code) ? _ : String.fromCodePoint(code);
    })
    .replace(/&#(\d+);/g, (_, dec) => {
      const code = parseInt(dec, 10);
      return Number.isNaN(code) ? _ : String.fromCodePoint(code);
    })
    .replace(/\s+/g, ' ')
    .trim();
}

function resolveImageUrl(raw: string | null | undefined, pageUrl: string): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.startsWith('data:')) return null;
  try {
    if (trimmed.startsWith('//')) {
      return `https:${trimmed}`;
    }
    return new URL(trimmed, pageUrl).toString();
  } catch {
    return null;
  }
}

function parsePriceNumber(raw: unknown): number | null {
  if (typeof raw === 'number' && Number.isFinite(raw) && raw > 0) {
    return Math.round(raw * 100) / 100;
  }
  if (typeof raw !== 'string') return null;

  const cleaned = raw.trim().replace(/,/g, '');
  const match = cleaned.match(/(\d+(?:\.\d{1,2})?)/);
  if (!match) return null;
  const num = parseFloat(match[1]);
  if (!Number.isFinite(num) || num <= 0 || num > 1000000) return null;
  return Math.round(num * 100) / 100;
}

function cleanTitle(raw: string | null): string | null {
  if (!raw) return null;
  let title = decodeHtmlEntities(raw);
  // Remove common boilerplate prefixes/suffixes from major retailers
  title = title
    .replace(/^Amazon\.com\s*:\s*/i, '')
    .replace(/\s*[-|:]\s*(Amazon\.com|Target|Walmart\.com|Etsy|Best Buy|Nordstrom|Sephora|REI).*$/i, '')
    .trim();
  if (!title) return null;
  // Cap overly verbose SEO titles
  return title.length > 180 ? `${title.slice(0, 177).trim()}...` : title;
}

function getMetaContent(html: string, keys: string[]): string | null {
  for (const key of keys) {
    const escaped = key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const patterns = [
      new RegExp(`<meta[^>]+(?:property|name|itemprop)=["']${escaped}["'][^>]+content=["']([^"']+)["']`, 'i'),
      new RegExp(`<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name|itemprop)=["']${escaped}["']`, 'i'),
    ];
    for (const pattern of patterns) {
      const match = html.match(pattern);
      if (match && match[1]?.trim()) {
        return decodeHtmlEntities(match[1]);
      }
    }
  }
  return null;
}

/**
 * Recursively searches JSON-LD blocks for a Schema.org Product entity.
 */
function extractFromJsonLd(html: string, pageUrl: string): Partial<ExtractedMetadata> {
  const result: Partial<ExtractedMetadata> = {};
  const scriptRegex = /<script[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi;

  const findProduct = (node: unknown): Record<string, unknown> | null => {
    if (!node || typeof node !== 'object') return null;
    if (Array.isArray(node)) {
      for (const item of node) {
        const found = findProduct(item);
        if (found) return found;
      }
      return null;
    }

    const obj = node as Record<string, unknown>;
    const rawType = obj['@type'];
    const types = Array.isArray(rawType) ? rawType : typeof rawType === 'string' ? [rawType] : [];
    if (types.some((t) => typeof t === 'string' && t.toLowerCase().includes('product'))) {
      return obj;
    }

    if (obj['@graph']) {
      const found = findProduct(obj['@graph']);
      if (found) return found;
    }

    if (obj['mainEntity']) {
      const found = findProduct(obj['mainEntity']);
      if (found) return found;
    }

    return null;
  };

  let match: RegExpExecArray | null;
  while ((match = scriptRegex.exec(html)) !== null) {
    const jsonText = match[1]?.trim();
    if (!jsonText) continue;

    try {
      const parsed = JSON.parse(jsonText);
      const product = findProduct(parsed);
      if (!product) continue;

      if (!result.title && typeof product.name === 'string') {
        result.title = cleanTitle(product.name);
      }

      if (!result.imageUrl && product.image) {
        const img = product.image;
        if (typeof img === 'string') {
          result.imageUrl = resolveImageUrl(img, pageUrl);
        } else if (Array.isArray(img)) {
          const first = img[0];
          if (typeof first === 'string') {
            result.imageUrl = resolveImageUrl(first, pageUrl);
          } else if (first && typeof first === 'object' && typeof (first as Record<string, unknown>).url === 'string') {
            result.imageUrl = resolveImageUrl((first as Record<string, unknown>).url as string, pageUrl);
          }
        } else if (typeof img === 'object' && typeof (img as Record<string, unknown>).url === 'string') {
          result.imageUrl = resolveImageUrl((img as Record<string, unknown>).url as string, pageUrl);
        }
      }

      if (result.approxPrice == null && product.offers) {
        const offersList = Array.isArray(product.offers) ? product.offers : [product.offers];
        for (const offer of offersList) {
          if (!offer || typeof offer !== 'object') continue;
          const o = offer as Record<string, unknown>;
          const candidatePrice =
            parsePriceNumber(o.price) ??
            parsePriceNumber(o.lowPrice) ??
            parsePriceNumber((o.priceSpecification as Record<string, unknown> | undefined)?.price);
          if (candidatePrice !== null) {
            result.approxPrice = candidatePrice;
            if (typeof o.priceCurrency === 'string' && o.priceCurrency.trim()) {
              result.currency = o.priceCurrency.trim().toUpperCase();
            }
            break;
          }
        }
      }
    } catch {
      // Ignore malformed JSON-LD script blocks
    }
  }

  return result;
}

function parseHtmlMetadata(html: string, pageUrl: string): ExtractedMetadata {
  const jsonLd = extractFromJsonLd(html, pageUrl);

  // 1. Title
  let title =
    jsonLd.title ||
    cleanTitle(getMetaContent(html, ['og:title', 'twitter:title'])) ||
    null;

  if (!title) {
    // Amazon productTitle span fallback
    const amazonTitle = html.match(/<span[^>]*id=["']productTitle["'][^>]*>([\s\S]*?)<\/span>/i);
    if (amazonTitle?.[1]) {
      title = cleanTitle(amazonTitle[1].replace(/<[^>]+>/g, ''));
    }
  }

  if (!title) {
    const titleTag = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
    if (titleTag?.[1]) {
      title = cleanTitle(titleTag[1]);
    }
  }

  // Filter out bot-check / generic error titles
  if (
    title &&
    /^(robot check|access denied|just a moment|attention required|403 forbidden|404 not found|page not found)$/i.test(
      title.trim()
    )
  ) {
    title = null;
  }

  // 2. Image
  let imageUrl =
    jsonLd.imageUrl ||
    resolveImageUrl(
      getMetaContent(html, ['og:image:secure_url', 'og:image', 'twitter:image', 'twitter:image:src']),
      pageUrl
    );

  if (!imageUrl) {
    // Amazon landingImage / hiRes fallback
    const amazonImg =
      html.match(/data-old-hires=["'](https?:\/\/[^"']+)["']/i) ||
      html.match(/"hiRes"\s*:\s*"(https?:\/\/[^"]+)"/i) ||
      html.match(/"large"\s*:\s*"(https?:\/\/[^"]+)"/i);
    if (amazonImg?.[1]) {
      imageUrl = resolveImageUrl(amazonImg[1], pageUrl);
    }
  }

  // 3. Price
  let approxPrice: number | null = jsonLd.approxPrice ?? null;
  if (approxPrice === null) {
    const metaPrice = getMetaContent(html, [
      'product:price:amount',
      'og:price:amount',
      'twitter:data1',
      'price',
    ]);
    approxPrice = parsePriceNumber(metaPrice);
  }

  if (approxPrice === null) {
    // Common JSON embedded price patterns (Shopify, Amazon, Next.js __NEXT_DATA__, etc.)
    const embeddedMatch =
      html.match(/"priceAmount"\s*:\s*([0-9]+(?:\.[0-9]{1,2})?)/i) ||
      html.match(/"price"\s*:\s*["']?([0-9]+(?:\.[0-9]{2}))["']?/i) ||
      html.match(/class=["'][^"']*a-offscreen[^"']*["'][^>]*>\s*\$?\s*([0-9,]+(?:\.[0-9]{2})?)/i);
    if (embeddedMatch?.[1]) {
      approxPrice = parsePriceNumber(embeddedMatch[1]);
    }
  }

  // 4. Currency
  const currency =
    jsonLd.currency ||
    getMetaContent(html, ['product:price:currency', 'og:price:currency', 'priceCurrency'])?.toUpperCase() ||
    'USD';

  return {
    url: cleanTrackingParams(pageUrl),
    title,
    imageUrl,
    approxPrice,
    currency: currency.length === 3 ? currency : 'USD',
  };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), {
      status: 405,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  try {
    // Verify caller is an authenticated Supabase user
    const authHeader = req.headers.get('Authorization');
    const supabaseUrl = Deno.env.get('SUPABASE_URL') || '';
    const supabaseAnonKey = Deno.env.get('SUPABASE_ANON_KEY') || '';

    if (!authHeader) {
      return new Response(JSON.stringify({ error: 'Missing Authorization header' }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    if (supabaseUrl && supabaseAnonKey) {
      const supabase = createClient(supabaseUrl, supabaseAnonKey, {
        global: { headers: { Authorization: authHeader } },
      });
      const { data: { user }, error: authError } = await supabase.auth.getUser();
      if (authError || !user) {
        return new Response(JSON.stringify({ error: 'Unauthorized' }), {
          status: 401,
          headers: { ...corsHeaders, 'Content-Type': 'application/json' },
        });
      }
    }

    const body = await req.json().catch(() => ({}));
    const rawInput = typeof body?.url === 'string' ? body.url : '';
    const extractedUrl = extractFirstUrl(rawInput);

    if (!extractedUrl || !isSafePublicUrl(extractedUrl)) {
      return new Response(
        JSON.stringify({ error: 'Please provide a valid public http(s) URL.' }),
        {
          status: 400,
          headers: { ...corsHeaders, 'Content-Type': 'application/json' },
        }
      );
    }

    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), 6500);

    try {
      const response = await fetch(extractedUrl, {
        method: 'GET',
        redirect: 'follow',
        signal: controller.signal,
        headers: {
          'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1',
          Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          'Accept-Language': 'en-US,en;q=0.9',
        },
      });

      clearTimeout(timeoutId);

      const finalUrl = isSafePublicUrl(response.url) ? response.url : extractedUrl;
      if (!response.ok) {
        return new Response(
          JSON.stringify({
            url: cleanTrackingParams(finalUrl),
            title: null,
            imageUrl: null,
            approxPrice: null,
            currency: 'USD',
          } satisfies ExtractedMetadata),
          {
            status: 200,
            headers: { ...corsHeaders, 'Content-Type': 'application/json' },
          }
        );
      }

      // Limit body read to ~512KB so huge pages don't consume excess memory
      const reader = response.body?.getReader();
      let html = '';
      if (reader) {
        const decoder = new TextDecoder('utf-8', { fatal: false });
        let bytesRead = 0;
        const MAX_BYTES = 512 * 1024;
        while (bytesRead < MAX_BYTES) {
          const { done, value } = await reader.read();
          if (done) break;
          bytesRead += value.byteLength;
          html += decoder.decode(value, { stream: true });
        }
        html += decoder.decode();
        reader.cancel().catch(() => {});
      } else {
        html = (await response.text()).slice(0, 512 * 1024);
      }

      const metadata = parseHtmlMetadata(html, finalUrl);
      return new Response(JSON.stringify(metadata), {
        status: 200,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    } catch {
      clearTimeout(timeoutId);
      return new Response(
        JSON.stringify({
          url: cleanTrackingParams(extractedUrl),
          title: null,
          imageUrl: null,
          approxPrice: null,
          currency: 'USD',
        } satisfies ExtractedMetadata),
        {
          status: 200,
          headers: { ...corsHeaders, 'Content-Type': 'application/json' },
        }
      );
    }
  } catch (err: any) {
    return new Response(JSON.stringify({ error: err?.message || 'Unexpected error' }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }
});

