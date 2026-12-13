import { io, Socket } from 'socket.io-client';
import Cookies from 'js-cookie';
import { refreshAuthSession } from './api';

const SOCKET_URL = process.env.NEXT_PUBLIC_SOCKET_URL || 'http://186.64.123.103';

let socket: Socket | null = null;
let refreshingSocketAuth = false;
let tokenRefreshListenerBound = false;

function setSocketAuthFromCookie() {
  const token = Cookies.get('token');
  if (socket) {
    socket.auth = { token };
  }
  return token;
}

function bindTokenRefreshListener() {
  if (tokenRefreshListenerBound || typeof window === 'undefined') return;
  tokenRefreshListenerBound = true;
  window.addEventListener('boston:tokenRefreshed', () => {
    if (!socket) return;
    setSocketAuthFromCookie();
    if (socket.connected) {
      socket.disconnect().connect();
    } else {
      socket.connect();
    }
  });
}

async function refreshAndReconnectSocket() {
  if (!socket || refreshingSocketAuth) return;
  refreshingSocketAuth = true;
  try {
    const refreshed = await refreshAuthSession();
    if (!refreshed && !Cookies.get('token')) {
      disconnectSocket();
      if (typeof window !== 'undefined' && window.location.pathname !== '/login') {
        window.location.href = '/login';
      }
    }
  } finally {
    refreshingSocketAuth = false;
  }
}

export function getSocket(): Socket {
  bindTokenRefreshListener();
  if (!socket) {
    const token = Cookies.get('token');
    socket = io(SOCKET_URL, {
      transports: ['websocket', 'polling'],
      auth: { token },
      reconnection: true,
      reconnectionAttempts: Infinity,
      reconnectionDelay: 2000,
    });

    socket.io.on('reconnect_attempt', () => {
      setSocketAuthFromCookie();
    });

    socket.on('connect', () => {
      console.log('✅ Socket connected:', socket?.id);
      const latestToken = Cookies.get('token');
      if (latestToken) {
        setSocketAuthFromCookie();
      }
      socket?.emit('join-admin');
      console.log('📡 Emitted join-admin with token present:', Boolean(latestToken));
    });

    socket.on('connect_error', (err) => {
      console.error('❌ Socket connection error:', err.message);
      if (err.message?.startsWith('Unauthorized')) {
        void refreshAndReconnectSocket();
      }
    });

    socket.on('disconnect', (reason) => {
      console.log('🔌 Socket disconnected:', reason);
      if (reason === 'io server disconnect') {
        void refreshAndReconnectSocket();
      }
    });
  } else if (!socket.connected) {
    setSocketAuthFromCookie();
    socket.connect();
  }
  return socket;
}

export function disconnectSocket() {
  if (socket) {
    socket.disconnect();
    socket = null;
  }
}
