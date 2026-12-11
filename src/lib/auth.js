import { supabase } from './supabase.js';

function requireClient() {
  if (!supabase) throw new Error('O serviço ainda não está configurado.');
  return supabase;
}

export async function signUp({ username, displayName, email, password }) {
  const client = requireClient();
  const normalizedUsername = username.trim();
  const usernameTakenMessage = 'Este nome de usuário já está em uso. Escolha outro.';
  const usernameExists = async () => {
    const { data: profile, error: lookupError } = await client.from('profiles')
      .select('username').eq('username', normalizedUsername).maybeSingle();
    if (lookupError) throw lookupError;
    return Boolean(profile);
  };
  let taken;
  try {
    taken = await usernameExists();
  } catch {
    throw new Error('Não foi possível verificar o nome de usuário. Tente novamente.');
  }
  if (taken) throw new Error(usernameTakenMessage);

  const { data, error } = await client.auth.signUp({
    email,
    password,
    options: {
      data: { username: normalizedUsername, display_name: displayName.trim() },
      emailRedirectTo: window.location.origin + window.location.pathname
    }
  });
  if (error) {
    // Another signup may claim the username after the availability check.
    // Recheck database failures without masking unrelated signup errors.
    if (error.code === 'unexpected_failure' || error.message === 'Database error saving new user') {
      let nowTaken = false;
      try { nowTaken = await usernameExists(); } catch {}
      if (nowTaken) throw new Error(usernameTakenMessage);
    }
    throw error;
  }
  return data;
}

export async function resendSignupConfirmation(email) {
  const client = requireClient();
  const { error } = await client.auth.resend({
    type: 'signup',
    email: email.trim().toLowerCase(),
    options: {
      emailRedirectTo: window.location.origin + window.location.pathname
    }
  });
  if (error) throw error;
}

export async function signIn({ email, password }) {
  const { data, error } = await requireClient().auth.signInWithPassword({ email, password });
  if (error) throw error;
  return data;
}

export async function signInWithUsername({ username, password }) {
  const client = requireClient();
  const { data, error } = await client.functions.invoke('username-login', {
    body: { username: username.trim(), password }
  });
  if (error || !data?.session) {
    throw new Error(data?.error || 'Usuário ou senha incorretos.');
  }
  const { data: sessionData, error: sessionError } = await client.auth.setSession({
    access_token: data.session.access_token,
    refresh_token: data.session.refresh_token
  });
  if (sessionError) throw sessionError;
  return sessionData;
}

export async function signOut() {
  const { error } = await requireClient().auth.signOut();
  if (error) throw error;
}

export async function requestPasswordReset(identifier) {
  const { data, error } = await requireClient().functions.invoke('username-login', {
    body: { action: 'recover', identifier: identifier.trim() }
  });
  if (error || !data?.success) {
    throw new Error(data?.error || 'Não foi possível solicitar a recuperação. Tente novamente.');
  }
}