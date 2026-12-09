import { DarkTheme, DefaultTheme, ThemeProvider, Stack, useRouter } from 'expo-router';
import * as Linking from 'expo-linking';
import * as SplashScreen from 'expo-splash-screen';
import { StatusBar } from 'expo-status-bar';
import React, { useEffect } from 'react';
import { useColorScheme, View, ActivityIndicator } from 'react-native';

import { AuthProvider, useAuth } from '@/context/auth';
import { Colors } from '@/constants/theme';

SplashScreen.preventAutoHideAsync().catch(() => {});

function RootNavigator() {
  const { isLoading } = useAuth();
  const colorScheme = useColorScheme();
  const colors = Colors[colorScheme === 'dark' ? 'dark' : 'light'];

  const url = Linking.useURL();
  const router = useRouter();

  useEffect(() => {
    if (!isLoading) {
      SplashScreen.hideAsync().catch(() => {});
    }
  }, [isLoading]);

  useEffect(() => {
    if (url && !isLoading) {
      try {
        const parsed = Linking.parse(url);
        const route = parsed.path || parsed.hostname || '';
        if (route === 'occasions') {
          router.push('/(app)/(tabs)/occasions');
        } else if (route === 'my-list') {
          router.push('/(app)/(tabs)/my-list');
        } else if (route === 'shared') {
          router.push('/(app)/(tabs)/shared');
        } else if (route === 'add-item') {
          const sharedUrl =
            typeof parsed.queryParams?.url === 'string' ? parsed.queryParams.url : undefined;
          const sharedTitle =
            typeof parsed.queryParams?.title === 'string' ? parsed.queryParams.title : undefined;
          router.push({
            pathname: '/(app)/add-item',
            params: {
              ...(sharedUrl ? { url: sharedUrl } : {}),
              ...(sharedTitle ? { title: sharedTitle } : {}),
            },
          });
        }
      } catch (e) {
        console.warn('Failed to parse deep link:', e);
      }
    }
  }, [url, isLoading]);

  if (isLoading) {
    return (
      <View
        style={{
          flex: 1,
          justifyContent: 'center',
          alignItems: 'center',
          backgroundColor: colors.background,
        }}>
        <ActivityIndicator size="large" color={colors.primary} />
      </View>
    );
  }

  return (
    <Stack screenOptions={{ headerShown: false }}>
      <Stack.Screen name="index" />
      <Stack.Screen name="(auth)" options={{ animation: 'fade' }} />
      <Stack.Screen name="(app)" options={{ animation: 'fade' }} />
    </Stack>
  );
}

export default function RootLayout() {
  const colorScheme = useColorScheme();

  return (
    <ThemeProvider value={colorScheme === 'dark' ? DarkTheme : DefaultTheme}>
      <AuthProvider>
        <RootNavigator />
        <StatusBar style={colorScheme === 'dark' ? 'light' : 'dark'} />
      </AuthProvider>
    </ThemeProvider>
  );
}
