import { ExtensionStorage } from '@bacons/apple-targets';
import { Session } from '@supabase/supabase-js';
import { Platform } from 'react-native';
import { SUPABASE_ANON_KEY, SUPABASE_URL } from '@/lib/supabase';

const APP_GROUP = 'group.com.calebsiegel.wishlist';
const SHARE_AUTH_STORAGE_KEY = 'wishlist_share_auth_session';

export interface SharedAuthSession {
  supabaseUrl: string;
  supabaseAnonKey: string;
  accessToken: string;
  refreshToken: string;
  expiresAt: number; // Unix timestamp in seconds
  userId: string;
  userEmail?: string;
  refreshedByExtension?: boolean;
  updatedAt: string;
}

let storageInstance: ExtensionStorage | null = null;
function getStorage(): ExtensionStorage | null {
  if (Platform.OS !== 'ios') return null;
  try {
    if (!storageInstance) {
      storageInstance = new ExtensionStorage(APP_GROUP);
    }
    return storageInstance;
  } catch (e) {
    console.warn('ExtensionStorage unavailable:', e);
    return null;
  }
}

export const ShareAuthService = {
  /**
   * Syncs the active Supabase session to the iOS App Group so the native Share Extension
   * can save wishlist items directly without leaving the shopping app.
   */
  syncSession(session: Session | null): void {
    if (Platform.OS !== 'ios') return;

    try {
      const storage = getStorage();
      if (!storage) return;

      if (!session || !session.access_token || !session.refresh_token || !session.user) {
        this.clearSession();
        return;
      }

      const payload: SharedAuthSession = {
        supabaseUrl: SUPABASE_URL,
        supabaseAnonKey: SUPABASE_ANON_KEY,
        accessToken: session.access_token,
        refreshToken: session.refresh_token,
        expiresAt: session.expires_at ?? Math.floor(Date.now() / 1000) + 3600,
        userId: session.user.id,
        userEmail: session.user.email,
        refreshedByExtension: false,
        updatedAt: new Date().toISOString(),
      };

      storage.set(SHARE_AUTH_STORAGE_KEY, JSON.stringify(payload));
    } catch (e) {
      console.warn('Failed to sync share auth session:', e);
    }
  },

  /**
   * Reads the shared session stored in the iOS App Group.
   */
  getSharedSession(): SharedAuthSession | null {
    if (Platform.OS !== 'ios') return null;

    try {
      const storage = getStorage();
      const raw = storage?.get(SHARE_AUTH_STORAGE_KEY);
      if (!raw || typeof raw !== 'string') return null;
      return JSON.parse(raw) as SharedAuthSession;
    } catch {
      return null;
    }
  },

  /**
   * Checks whether the iOS Share Extension rotated the Supabase refresh token while
   * the main app was backgrounded, returning the refreshed tokens so the main app
   * can adopt them without getting logged out.
   */
  consumeExtensionRefreshedTokens(): { access_token: string; refresh_token: string } | null {
    const shared = this.getSharedSession();
    if (!shared || !shared.refreshedByExtension) {
      return null;
    }

    // Clear the flag immediately to prevent redundant re-adoption
    try {
      const storage = getStorage();
      if (storage) {
        storage.set(
          SHARE_AUTH_STORAGE_KEY,
          JSON.stringify({
            ...shared,
            refreshedByExtension: false,
          })
        );
      }
    } catch {
      // ignore
    }

    return {
      access_token: shared.accessToken,
      refresh_token: shared.refreshToken,
    };
  },

  /**
   * Clears the shared session from the iOS App Group on sign out.
   */
  clearSession(): void {
    if (Platform.OS !== 'ios') return;

    try {
      const storage = getStorage();
      if (!storage) return;
      storage.set(SHARE_AUTH_STORAGE_KEY, '');
    } catch (e) {
      console.warn('Failed to clear share auth session:', e);
    }
  },
};

