import axios from 'axios';
import Cookies from 'js-cookie';

const API_URL = process.env.NEXT_PUBLIC_API_URL || 'http://186.64.123.103/api';
const COOKIE_OPTIONS = { expires: 7 };

const api = axios.create({
  baseURL: API_URL,
  headers: { 'Content-Type': 'application/json' },
});

let refreshPromise: Promise<boolean> | null = null;

export function clearSession() {
  Cookies.remove('token');
  Cookies.remove('refreshToken');
  Cookies.remove('user');
}

export async function refreshAuthSession(): Promise<boolean> {
  if (refreshPromise) return refreshPromise;

  refreshPromise = (async () => {
    const refreshToken = Cookies.get('refreshToken');
    if (!refreshToken) return false;

    try {
      const res = await axios.post(`${API_URL}/auth/refresh`, { refreshToken });
      const data = res.data?.data || res.data;
      const token = data?.token;
      const nextRefreshToken = data?.refreshToken;
      const user = data?.user;

      if (!token) return false;

      Cookies.set('token', token, COOKIE_OPTIONS);
      if (nextRefreshToken) {
        Cookies.set('refreshToken', nextRefreshToken, COOKIE_OPTIONS);
      }
      if (user) {
        Cookies.set('user', JSON.stringify(user), COOKIE_OPTIONS);
      }

      if (typeof window !== 'undefined') {
        window.dispatchEvent(new Event('boston:tokenRefreshed'));
      }

      return true;
    } catch (err: any) {
      const status = err?.response?.status;
      if (status === 400 || status === 401 || status === 403) {
        clearSession();
      }
      return false;
    }
  })();

  try {
    return await refreshPromise;
  } finally {
    refreshPromise = null;
  }
}

api.interceptors.request.use((config) => {
  const token = Cookies.get('token');
  if (token) {
    config.headers.Authorization = `Bearer ${token}`;
  }
  return config;
});

api.interceptors.response.use(
  (res) => res,
  async (err) => {
    const originalRequest = err.config as any;
    const status = err.response?.status;
    const url = originalRequest?.url || '';
    const isAuthRequest = url.includes('/auth/login') || url.includes('/auth/refresh');

    if (status === 401 && originalRequest && !originalRequest._retry && !isAuthRequest) {
      originalRequest._retry = true;
      if (await refreshAuthSession()) {
        const token = Cookies.get('token');
        if (token) {
          originalRequest.headers.Authorization = `Bearer ${token}`;
        }
        return api(originalRequest);
      }
    }

    if (status === 401 && !isAuthRequest) {
      clearSession();
      if (typeof window !== 'undefined') {
        window.location.href = '/login';
      }
    }
    return Promise.reject(err);
  }
);

export default api;
