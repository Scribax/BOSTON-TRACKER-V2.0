// ==========================================
// AUTH CONTROLLER - TypeScript Edition
// ==========================================

import { Response } from 'express';
import jwt from 'jsonwebtoken';
import { Op } from 'sequelize';

import { getJwtExpire, getJwtRefreshExpire, getJwtSecret } from '@config/auth';
import { User, Trip, Location, sequelize } from '@models/index';
import { Server as SocketIOServer } from 'socket.io';
import { calculateTotalDistance, filterGPSNoise, calculateAverageSpeed } from '@utils/geo';
import { clearDeliverySeen } from '@utils/connectionState';
import { clearDeliveryDestinations } from '@utils/deliveryDestinationStore';
import { isValidUuid } from '@utils/validation';
import type {
  ApiResponse,
  AuthenticatedRequest,
  LoginRequest,
  LoginResponse,
  RefreshRequest,
  UserDTO,
  CreateUserRequest,
} from '../types/index';

const generateToken = (id: string, role: string): string => {
  return jwt.sign({ id, role }, getJwtSecret(), { expiresIn: getJwtExpire() } as any);
};

const generateRefreshToken = (id: string, role: string): string => {
  return jwt.sign({ id, role, type: 'refresh' }, getJwtSecret(), { expiresIn: getJwtRefreshExpire() } as any);
};

const toUserDTO = (user: User): UserDTO => ({
  id: user.id,
  name: user.name,
  email: user.email,
  employeeId: user.employeeId,
  role: user.role,
  phone: user.phone,
  isActive: user.isActive,
  lastLogin: user.lastLogin,
});

// ==========================================
// LOGIN
// ==========================================

export const login = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<LoginResponse>>
): Promise<void> => {
  try {
    const { email, employeeId, password } = req.body as LoginRequest;

    if (!password || (!email && !employeeId)) {
      res.status(400).json({
        success: false,
        message: 'Por favor proporciona credenciales válidas',
        error: 'Missing credentials',
      });
      return;
    }

    const identifier = (email || employeeId || '').trim();
    const user: User | null = await User.findOne({
      where: {
        [Op.or]: [
          { email: { [Op.iLike]: identifier } },
          { employeeId: { [Op.iLike]: identifier } },
        ],
      },
    });

    if (!user || !(await user.matchPassword(password))) {
      res.status(401).json({
        success: false,
        message: 'Credenciales inválidas',
        error: 'Invalid credentials',
      });
      return;
    }

    if (!user.isActive) {
      res.status(401).json({
        success: false,
        message: 'Usuario desactivado',
        error: 'User inactive',
      });
      return;
    }

    user.lastLogin = new Date();
    await user.save({ validate: false } as any);

    const token = generateToken(user.id, user.role);
    const refreshToken = generateRefreshToken(user.id, user.role);

    res.json({
      success: true,
      message: 'Login exitoso',
      data: {
        success: true,
        message: 'Login exitoso',
        token,
        refreshToken,
        user: toUserDTO(user),
      },
    });
  } catch (error) {
    console.error('Login error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// GET CURRENT USER
// ==========================================

export const getCurrentUser = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ user: UserDTO }>>
): Promise<void> => {
  try {
    if (!req.user) {
      res.status(401).json({
        success: false,
        message: 'Usuario no autenticado',
        error: 'Not authenticated',
      });
      return;
    }

    res.json({
      success: true,
      data: { user: req.user },
    });
  } catch (error) {
    console.error('Get current user error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// REFRESH TOKEN
// ==========================================

export const refreshToken = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<LoginResponse>>
): Promise<void> => {
  try {
    const { refreshToken: token } = req.body as RefreshRequest;

    if (!token) {
      res.status(400).json({
        success: false,
        message: 'Refresh token requerido',
        error: 'Missing refresh token',
      });
      return;
    }

    const decoded = jwt.verify(token, getJwtSecret()) as { id: string; role?: string; type?: string };
    if (decoded.type !== 'refresh') {
      res.status(401).json({
        success: false,
        message: 'Refresh token inválido',
        error: 'Invalid refresh token',
      });
      return;
    }

    const user = await User.findByPk(decoded.id);
    if (!user || !user.isActive) {
      res.status(401).json({
        success: false,
        message: 'Usuario no válido',
        error: 'User invalid',
      });
      return;
    }

    const accessToken = generateToken(user.id, user.role);
    const newRefreshToken = generateRefreshToken(user.id, user.role);

    res.json({
      success: true,
      message: 'Token renovado',
      data: {
        success: true,
        message: 'Token renovado',
        token: accessToken,
        refreshToken: newRefreshToken,
        user: toUserDTO(user),
      },
    });
  } catch (error) {
    res.status(401).json({
      success: false,
      message: 'Refresh expirado o inválido',
      error: error instanceof Error ? error.message : 'Invalid refresh token',
    });
  }
};

// ==========================================
// LOGOUT
// ==========================================

export const logout = async (
  _req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  res.json({
    success: true,
    message: 'Sesión cerrada exitosamente',
  });
};

// ==========================================
// GET ALL USERS (Admin only)
// ==========================================

export const getAllUsers = async (
  _req: AuthenticatedRequest,
  res: Response<ApiResponse<{ users: UserDTO[]; count: number }>>
): Promise<void> => {
  try {
    const users = await User.findAll({
      attributes: { exclude: ['password'] },
      order: [['createdAt', 'DESC']],
    });

    const activeTrips = await Trip.findAll({
      where: { status: 'active' },
      attributes: ['id', 'deliveryId'],
    });
    const activeTripByDelivery = new Map<string, string>();
    for (const t of activeTrips) {
      activeTripByDelivery.set((t as any).deliveryId, (t as any).id);
    }

    const usersWithTripInfo = users.map((user) => {
      const userDTO = toUserDTO(user);
      const activeTripId = user.role === 'delivery' ? activeTripByDelivery.get(user.id) : undefined;
      if (activeTripId) {
        return {
          ...userDTO,
          hasActiveTrip: true,
          tripId: activeTripId,
        };
      }
      return userDTO;
    });

    res.json({
      success: true,
      data: usersWithTripInfo as unknown as UserDTO[],
      count: users.length,
    } as any);
  } catch (error) {
    console.error('Get all users error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// CREATE USER (Admin only)
// ==========================================

export const createUser = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ user: UserDTO }>>
): Promise<void> => {
  try {
    const { name, email, employeeId, password, role, phone } = req.body as CreateUserRequest;

    const cleanName = name?.trim();
    const cleanEmail = email?.trim() || undefined;
    const cleanEmployeeId = employeeId?.trim() || undefined;
    const cleanPhone = phone?.trim() || undefined;

    if (!cleanName || !password || !role) {
      res.status(400).json({
        success: false,
        message: 'Nombre, contraseña y rol son requeridos',
        error: 'Missing required fields',
      });
      return;
    }

    if (role === 'admin' && !cleanEmail) {
      res.status(400).json({
        success: false,
        message: 'Email es requerido para administradores',
        error: 'Email required for admin',
      });
      return;
    }

    if (role === 'delivery' && !cleanEmployeeId) {
      res.status(400).json({
        success: false,
        message: 'ID de empleado es requerido para deliveries',
        error: 'EmployeeId required for delivery',
      });
      return;
    }

    if (cleanEmail) {
      const existingEmail = await User.findOne({ where: { email: cleanEmail } });
      if (existingEmail) {
        res.status(400).json({
          success: false,
          message: 'Email ya existe',
          error: 'Email already exists',
        });
        return;
      }
    }

    if (cleanEmployeeId) {
      const existingEmployeeId = await User.findOne({ where: { employeeId: cleanEmployeeId } });
      if (existingEmployeeId) {
        res.status(400).json({
          success: false,
          message: 'ID de empleado ya existe',
          error: 'EmployeeId already exists',
        });
        return;
      }
    }

    const createData: any = { name: cleanName, password, role, isActive: true };
    if (cleanEmail) createData.email = cleanEmail;
    if (cleanEmployeeId) createData.employeeId = cleanEmployeeId;
    if (cleanPhone) createData.phone = cleanPhone;

    const user = await User.create(createData);

    res.status(201).json({
      success: true,
      message: 'Usuario creado exitosamente',
      data: { user: toUserDTO(user) },
    });
  } catch (error) {
    console.error('Create user error:', error);
    const errMsg = error instanceof Error ? error.message : String(error);
    res.status(500).json({
      success: false,
      message: `Error creando usuario: ${errMsg}`,
      error: errMsg,
    });
  }
};

// ==========================================
// UPDATE USER (Admin only)
// ==========================================

export const updateUser = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ user: UserDTO }>>
): Promise<void> => {
  try {
    const { id } = req.params;
    if (!isValidUuid(id)) {
      res.status(400).json({ success: false, message: 'ID de usuario inválido', error: 'Invalid UUID' });
      return;
    }

    const { name, email, employeeId, password, role, phone, isActive } = req.body;

    if (req.user?.id === id && isActive === false) {
      res.status(400).json({
        success: false,
        message: 'No podés desactivar tu propio usuario',
        error: 'Cannot deactivate self',
      });
      return;
    }

    const user = await User.findByPk(id);

    if (!user) {
      res.status(404).json({
        success: false,
        message: 'Usuario no encontrado',
        error: 'User not found',
      });
      return;
    }

    const nextRole = role || user.role;
    const nextEmail = typeof email === 'string' ? email.trim() || null : user.email ?? null;
    const nextEmployeeId =
      typeof employeeId === 'string' ? employeeId.trim() || null : user.employeeId ?? null;

    if (nextRole === 'admin' && !nextEmail) {
      res.status(400).json({
        success: false,
        message: 'Email es requerido para administradores',
        error: 'Email required for admin',
      });
      return;
    }

    if (nextRole === 'delivery' && !nextEmployeeId) {
      res.status(400).json({
        success: false,
        message: 'ID de empleado es requerido para deliveries',
        error: 'EmployeeId required for delivery',
      });
      return;
    }

    if (nextEmail) {
      const existingEmail = await User.findOne({
        where: { email: nextEmail, id: { [Op.ne]: id } },
      });
      if (existingEmail) {
        res.status(400).json({
          success: false,
          message: 'Email ya existe',
          error: 'Email already exists',
        });
        return;
      }
    }

    if (nextEmployeeId) {
      const existingEmployeeId = await User.findOne({
        where: { employeeId: nextEmployeeId, id: { [Op.ne]: id } },
      });
      if (existingEmployeeId) {
        res.status(400).json({
          success: false,
          message: 'ID de empleado ya existe',
          error: 'EmployeeId already exists',
        });
        return;
      }
    }

    if (typeof name === 'string' && name.trim()) user.name = name.trim();
    if (typeof email === 'string') user.email = nextEmail as any;
    if (typeof employeeId === 'string') user.employeeId = nextEmployeeId as any;
    if (typeof password === 'string' && password.length > 0) user.password = password;
    if (role) user.role = role;
    if (typeof phone === 'string') user.phone = phone.trim() || (null as any);
    if (typeof isActive === 'boolean') user.isActive = isActive;

    await user.save();

    if (isActive === false) {
      const io = getIO(req);
      await stopActiveTrip(id, io);
      io.to(`delivery-${id}`).emit('forceLogout', {
        reason: 'Tu cuenta fue desactivada por el administrador.',
      });
      await disconnectUserSockets(io, id);
    }

    res.json({
      success: true,
      message: 'Usuario actualizado exitosamente',
      data: { user: toUserDTO(user) },
    });
  } catch (error) {
    console.error('Update user error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// DELETE USER (Admin only)
// ==========================================

const getIO = (req: AuthenticatedRequest): SocketIOServer => {
  return (req as AuthenticatedRequest & { io: SocketIOServer }).io;
};

const disconnectUserSockets = async (io: SocketIOServer, userId: string): Promise<void> => {
  const sockets = await io.fetchSockets();
  for (const s of sockets) {
    if (s.data?.userId === userId) {
      s.disconnect(true);
    }
  }
};

const stopActiveTrip = async (userId: string, io: SocketIOServer): Promise<void> => {
  const activeTrip = await Trip.findOne({ where: { deliveryId: userId, status: 'active' } });
  if (!activeTrip) return;

  const locations = await Location.findAll({
    where: { tripId: (activeTrip as any).id },
    order: [['timestamp', 'ASC']],
  });
  const filtered = filterGPSNoise(locations as unknown as Location[]);
  const finalMileage = calculateTotalDistance(filtered);
  const finalDuration = activeTrip.getDuration();
  const finalAvgSpeed = calculateAverageSpeed(filtered, finalDuration);

  (activeTrip as any).endTime = new Date();
  (activeTrip as any).status = 'completed';
  (activeTrip as any).mileage = finalMileage;
  (activeTrip as any).duration = finalDuration;
  (activeTrip as any).averageSpeed = finalAvgSpeed;
  await activeTrip.save();

  io.to('admins').emit('tripCompleted', {
    tripId: (activeTrip as any).id,
    deliveryId: userId,
    endTime: (activeTrip as any).endTime,
    totalMileage: (activeTrip as any).mileage,
    duration: (activeTrip as any).duration,
  } as any);

  io.to('admins').emit('tripStopped', {
    tripId: (activeTrip as any).id,
    deliveryId: userId,
    endTime: (activeTrip as any).endTime,
  });

  io.to(`delivery-${userId}`).emit('tripStopped', {
    tripId: (activeTrip as any).id,
    deliveryId: userId,
    endTime: (activeTrip as any).endTime,
    totalMileage: (activeTrip as any).mileage,
    duration: (activeTrip as any).duration,
    stoppedBy: 'admin',
    message: 'Tu viaje ha sido detenido',
  });
};

export const deleteUser = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id } = req.params;
    if (!isValidUuid(id)) {
      res.status(400).json({ success: false, message: 'ID de usuario inválido', error: 'Invalid UUID' });
      return;
    }

    if (req.user?.id === id) {
      res.status(400).json({
        success: false,
        message: 'No podés eliminar tu propio usuario',
        error: 'Cannot delete self',
      });
      return;
    }

    const user = await User.findByPk(id);

    if (!user) {
      res.status(404).json({
        success: false,
        message: 'Usuario no encontrado',
        error: 'User not found',
      });
      return;
    }

    const io = getIO(req);

    await stopActiveTrip(id, io);

    io.to(`delivery-${id}`).emit('forceLogout', {
      reason: 'Tu cuenta fue eliminada por el administrador.',
    });
    await disconnectUserSockets(io, id);

    await sequelize.transaction(async (transaction) => {
      const userTrips = await Trip.findAll({
        where: { deliveryId: id },
        attributes: ['id'],
        transaction,
      });
      const tripIds = userTrips.map((t) => (t as any).id as string);
      if (tripIds.length > 0) {
        await Location.destroy({ where: { tripId: tripIds }, transaction });
        await Trip.destroy({ where: { deliveryId: id }, transaction });
      }
      await user.destroy({ transaction });
    });

    clearDeliverySeen(id);
    clearDeliveryDestinations(id);

    res.json({
      success: true,
      message: 'Usuario eliminado exitosamente',
    });
  } catch (error) {
    console.error('Delete user error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};
