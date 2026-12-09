import { supabase } from '@/lib/supabase';

export interface LinkMetadata {
  url?: string | null;
  title: string | null;
  imageUrl: string | null;
  approxPrice: number | null;
  currency: string;
}

/**
 * Extracts the first valid http/https URL from a string (handles shared text like Amazon's).
 */
export function extractUrlFromText(input: string): string | null {
  const trimmed = input.trim();
  if (!trimmed) return null;

  if (isValidWebUrl(trimmed)) {
    return trimmed;
  }

  const match = trimmed.match(/https?:\/\/[^\s<>"{}|\\^`[\]]+/i);
  if (!match) return null;

  const candidate = match[0].replace(/[),.;!?]+$/, '');
  return isValidWebUrl(candidate) ? candidate : null;
}

/**
 * Validates that a string is a valid http or https URL.
 */
export function isValidWebUrl(url: string): boolean {
  try {
    const parsed = new URL(url.trim());
    return parsed.protocol === 'http:' || parsed.protocol === 'https:';
  } catch {
    return false;
  }
}

/**
 * Extracts OpenGraph and HTML metadata from a raw HTML string.
 */
function parseHtmlMetadata(html: string, pageUrl: string): LinkMetadata {
  const result: LinkMetadata = {
    url: pageUrl,
    title: null,
    imageUrl: null,
    approxPrice: null,
    currency: 'USD',
  };

  try {
    // 1. Extract Title
    const ogTitleMatch =
      html.match(/<meta[^>]*property=["']og:title["'][^>]*content=["']([^"']+)["']/i) ||
      html.match(/<meta[^>]*content=["']([^"']+)["'][^>]*property=["']og:title["']/i);
    if (ogTitleMatch && ogTitleMatch[1]) {
      result.title = decodeHtmlEntities(ogTitleMatch[1].trim());
    } else {
      const titleTagMatch = html.match(/<title[^>]*>([^<]+)<\/title>/i);
      if (titleTagMatch && titleTagMatch[1]) {
        result.title = decodeHtmlEntities(titleTagMatch[1].trim());
      }
    }

    // 2. Extract Image
    const ogImageMatch =
      html.match(/<meta[^>]*property=["']og:image["'][^>]*content=["']([^"']+)["']/i) ||
      html.match(/<meta[^>]*content=["']([^"']+)["'][^>]*property=["']og:image["']/i) ||
      html.match(/<meta[^>]*name=["']twitter:image["'][^>]*content=["']([^"']+)["']/i);
    if (ogImageMatch && ogImageMatch[1]) {
      let rawImageUrl = ogImageMatch[1].trim();
      if (rawImageUrl.startsWith('//')) {
        rawImageUrl = 'https:' + rawImageUrl;
      } else if (rawImageUrl.startsWith('/')) {
        try {
          const origin = new URL(pageUrl).origin;
          rawImageUrl = origin + rawImageUrl;
        } catch {
          // ignore
        }
      }
      result.imageUrl = rawImageUrl;
    }

    // 3. Extract Price
    const ogPriceMatch =
      html.match(/<meta[^>]*property=["'](?:og|product):price:amount["'][^>]*content=["']([^"']+)["']/i) ||
      html.match(/<meta[^>]*content=["']([^"']+)["'][^>]*property=["'](?:og|product):price:amount["']/i);

    if (ogPriceMatch && ogPriceMatch[1]) {
      const parsedNum = parseFloat(ogPriceMatch[1].replace(/[^0-9.]/g, ''));
      if (!isNaN(parsedNum)) {
        result.approxPrice = parsedNum;
      }
    } else {
      const jsonLdMatch = html.match(/"price"\s*:\s*["']?([0-9]+(?:\.[0-9]{2})?)["']?/i);
      if (jsonLdMatch && jsonLdMatch[1]) {
        const parsedNum = parseFloat(jsonLdMatch[1]);
        if (!isNaN(parsedNum)) {
          result.approxPrice = parsedNum;
        }
      }
    }

    // 4. Extract Currency
    const currencyMatch =
      html.match(/<meta[^>]*property=["'](?:og|product):price:currency["'][^>]*content=["']([^"']+)["']/i);
    if (currencyMatch && currencyMatch[1]) {
      result.currency = currencyMatch[1].trim().toUpperCase();
    }
  } catch (err) {
    console.warn('HTML metadata parsing error:', err);
  }

  return result;
}

function decodeHtmlEntities(str: string): string {
  return str
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#039;/g, "'")
    .replace(/&#39;/g, "'");
}

/**
 * Attempts server-side metadata extraction via the Supabase `scrape-metadata` Edge Function first,
 * falling back to direct client-side HTML extraction if the function is unavailable.
 * Never throws an error; returns partial or empty fields so the user can edit manually.
 */
export async function fetchLinkMetadata(rawUrl: string): Promise<LinkMetadata> {
  const emptyResult: LinkMetadata = {
    url: null,
    title: null,
    imageUrl: null,
    approxPrice: null,
    currency: 'USD',
  };

  const cleanUrl = extractUrlFromText(rawUrl);
  if (!cleanUrl) {
    return emptyResult;
  }

  // 1. Try server-side Edge Function (follows short links & parses JSON-LD / retailer markup)
  try {
    const { data, error } = await supabase.functions.invoke('scrape-metadata', {
      body: { url: cleanUrl },
    });

    if (!error && data && typeof data === 'object') {
      const meta = data as LinkMetadata;
      if (meta.title || meta.imageUrl || meta.approxPrice !== null) {
        return {
          url: meta.url || cleanUrl,
          title: meta.title ?? null,
          imageUrl: meta.imageUrl ?? null,
          approxPrice: typeof meta.approxPrice === 'number' ? meta.approxPrice : null,
          currency: meta.currency || 'USD',
        };
      }
    }
  } catch {
    // Fall back silently to direct client fetch
  }

  // 2. Fallback: direct client-side HTML fetch
  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), 4500);

  try {
    const response = await fetch(cleanUrl, {
      signal: controller.signal,
      headers: {
        'User-Agent':
          'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1',
        Accept: 'text/html,application/xhtml+xml',
      },
    });

    clearTimeout(timeoutId);

    if (!response.ok) {
      return { ...emptyResult, url: cleanUrl };
    }

    const html = await response.text();
    return parseHtmlMetadata(html, response.url || cleanUrl);
  } catch {
    clearTimeout(timeoutId);
    return { ...emptyResult, url: cleanUrl };
  }
}
