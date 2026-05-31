---
name: backend-patterns
description: Use this skill when writing or reviewing code in services/*/src/ — Express routes, services, repositories, schemas, middleware, or tests. Covers the project's dependency-injection convention, Zod-as-DTO-source-of-truth pattern, error-class-to-HTTP-status mapping, Prisma usage (custom output path, race-condition handling), and Jest test conventions. Skip for infra YAML, shell scripts, and Dockerfiles — the aws-infra-best-practices skill covers those.
---

# Backend patterns for this project

Two Node.js + TypeScript microservices (`users-service`, `orders-service`) sharing the same layered architecture. The patterns below are project-specific decisions, not generic Express/Prisma/Zod knowledge — those libraries' docs cover the basics.

## When this skill applies

Apply when working in:
- `services/*/src/` (routes, services, repositories, schemas, middleware)
- `services/*/src/**/*.test.ts` (Jest unit tests)
- `services/*/prisma/schema.prisma` (data model changes)
- `services/*/src/config.ts` (env-var contract)

Skip for `services/*/Dockerfile`, `services/*/infra/*.yml`, and anything under `infra/` — the `aws-infra-best-practices` skill covers those.

## Layered architecture

```
routes/      Express handlers — translate HTTP ↔ service calls. Own their error handler.
services/    Business logic — depend ONLY on I*Repository (the interface), never the Prisma impl.
repositories/  I*Repository interface + Prisma*Repository class. Convert Prisma rows ↔ domain models via a toX() mapper.
schemas/     Zod schemas — used twice: validate() middleware AND z.infer<typeof X> for the DTO type.
models/      Plain TypeScript domain types (User, Order). Re-export DTO types from schemas.
middleware/  validate() factory — generic Zod → Express middleware.
```

The package layout matches the dependency direction: routes depend on services, services depend on repositories (via interface), repositories depend on Prisma. Nothing reverses.

## Dependency injection (the dual-singleton pattern)

Two parallel composition chains exist intentionally:

### Production chain — built in `src/index.ts`
```typescript
process.env.DATABASE_URL = config.databaseUrl;
const prisma = new PrismaClient();
const userRepository = new PrismaUserRepository(prisma);
const userService = new UserService(userRepository);
const app = createApp(userService);
```
This is what runs. `index.ts` is the **only** file that imports `PrismaClient` directly.

### Module singletons — exported from each layer
```typescript
// userRepository.ts ends with:
export const userRepository: IUserRepository = new PrismaUserRepository(prisma);

// userService.ts ends with:
export const userService = new UserService(userRepository);
```
These exist for tests (via `jest.mock`) and for occasional convenience imports. Do **not** delete them as "redundant" — the test suite depends on the module-level singletons being there to mock.

### Tests inject mocks via `jest.mock`
```typescript
jest.mock('../repositories/userRepository', () => ({
  userRepository: { findAll: jest.fn(), findById: jest.fn(), /* ... */ },
}));
const mockRepo = userRepository as jest.Mocked<typeof userRepository>;
```
The service imports its singleton, the test replaces the module's exports with mocks. No real DB involved.

## Schemas are dual-purpose

Each schema in `src/schemas/` is used in two ways. Never define a separate TypeScript interface for a request body.

```typescript
// schemas/userSchemas.ts
export const createUserSchema = z.object({
  name: z.string().min(1).max(100),
  email: z.string().email(),
});
export type CreateUserDto = z.infer<typeof createUserSchema>;
```

```typescript
// routes/users.ts
router.post('/', validate(createUserSchema), async (req, res, next) => {
  const dto = req.body as CreateUserDto;  // ← type comes from schema, not a separate interface
  ...
});
```

The `validate()` middleware **mutates `req.body`** to the parsed (coerced, stripped) value. Handlers should expect the parsed form. If you need the raw body, capture it before `validate()`.

## Routes own their error handlers

Each `routes/*.ts` file ends with an Express error handler as the **last** `router.use()`:

```typescript
router.use((err: Error, _req, res, _next) => {
  if (err instanceof UserNotFoundError)  return res.status(404).json({ error: err.message });
  if (err instanceof EmailConflictError) return res.status(409).json({ error: err.message });
  res.status(500).json({ error: 'Internal server error' });
});
```

There is no global error middleware in `app.ts`. Each route file knows which errors its handlers can throw and maps them. New error classes go in the same `services/*.ts` file as the service that throws them.

| Error class | Status | Source |
|---|---|---|
| `UserNotFoundError` / `OrderNotFoundError` | 404 | `services/userService.ts` / `services/orderService.ts` |
| `EmailConflictError` | 409 | `services/userService.ts` |
| `InvalidOrderError` | 422 | `services/orderService.ts` (e.g., re-cancelling an already-cancelled order) |
| Zod validation failure | 400 (via `validate()`) | `middleware/validate.ts` |
| Unhandled | 500 | route's catch-all |

## Repository conventions

### Interface + class per resource
```typescript
export interface IUserRepository {
  findAll(): Promise<User[]>;
  findById(id: string): Promise<User | undefined>;
  // ... etc
}

export class PrismaUserRepository implements IUserRepository {
  constructor(private readonly db: PrismaClient) {}
  // ... methods
}
```
The interface is what the service depends on. Swapping ORMs = write a new class implementing the same interface.

### Mappers convert Prisma rows → domain models
```typescript
const toUser = (u: { id: string; createdAt: Date; ... }): User => ({
  ...u,
  createdAt: u.createdAt.toISOString(),  // Date → ISO string
});
```
- `Date` fields become ISO strings (domain models are JSON-serializable)
- `Decimal` fields become `number` via `.toNumber()` (see orderRepository)
- JSONB fields are cast through `unknown` to the typed array

The mapper hides Prisma's row shape from the service layer. If you query Prisma directly in tests, you'd get the row shape; through the repo, you get the domain model.

### Handle the unique-constraint race condition
```typescript
async create(dto: CreateUserDto): Promise<User> {
  if (await this.repo.findByEmail(dto.email)) {
    throw new EmailConflictError(dto.email);   // optimistic check
  }
  try {
    return await this.repo.save(user);
  } catch (err) {
    if (err instanceof Prisma.PrismaClientKnownRequestError && err.code === 'P2002') {
      throw new EmailConflictError(dto.email); // fallback if another request raced us
    }
    throw err;
  }
}
```
Two-layer defense: pre-check + catch-on-write. The pre-check is the common path; the catch handles the rare interleaved-write case. **Never rely on the pre-check alone** for uniqueness — it's not atomic.

### Soft-delete vs hard-delete via P2025
`delete(id)` returns `boolean` rather than throwing:
```typescript
try {
  await this.db.user.delete({ where: { id } });
  return true;
} catch (err) {
  if (err instanceof Prisma.PrismaClientKnownRequestError && err.code === 'P2025') {
    return false;   // row didn't exist
  }
  throw err;
}
```
Then the service decides whether "not found" is an error (`UserNotFoundError`) or a no-op. Repository is dumb; service has the semantics.

## Prisma specifics

### Custom client output path
`schema.prisma` has `output = "../generated/prisma-client"`. Generated client lives at `services/<svc>/generated/prisma-client/`, NOT `node_modules/@prisma/client`. **All imports must use the relative path**:

```typescript
import { Prisma, PrismaClient } from '../../generated/prisma-client';   // ✓
import { Prisma, PrismaClient } from '@prisma/client';                  // ✗ — won't have project types
```

### Migration workflow
- New migration: edit `prisma/schema.prisma` → `npx prisma migrate dev --name <change>` (requires running Postgres) → commit both the schema and the SQL file
- Regenerate client without migration: `npm run db:generate`
- Apply pending migrations: `npm run db:migrate` (this is also what runs in container `CMD`)
- Don't manually edit migration SQL files — Prisma tracks them by checksum

### Singleton Prisma client
```typescript
// src/prisma.ts
import { PrismaClient } from '../generated/prisma-client';
export const prisma = new PrismaClient();
```
One client per process. Multiple instances would leak connections. The repository pattern accepts a client in the constructor *for testability*, but at runtime there's always one `prisma` singleton.

## Configuration via `config.ts`

```typescript
export const config = {
  port: parseInt(process.env.PORT ?? '3000', 10),
  nodeEnv: process.env.NODE_ENV ?? 'development',
  serviceName: process.env.SERVICE_NAME ?? 'users-service',
  databaseUrl:
    process.env.DATABASE_URL ??
    `postgresql://${process.env.DB_USER ?? 'dbadmin'}:${encodeURIComponent(
      process.env.DB_PASSWORD ?? 'localpassword',
    )}@${process.env.DB_HOST ?? 'localhost'}:${process.env.DB_PORT ?? '5432'}/${
      process.env.DB_NAME ?? 'platform'
    }${sslMode}`,
};
```

Two paths:
- **Production**: ECS injects a fully-formed `DATABASE_URL` from Secrets Manager. The `??` short-circuits to that.
- **Local dev / tests**: individual `DB_*` vars from `.env`. URL is built with `encodeURIComponent(password)` so special characters survive parsing.

⚠ The `encodeURIComponent` is only on the fallback path. If you ever pre-format a `DATABASE_URL` outside this file (e.g., in CFN), make sure the password is URL-safe — see the aws-infra-best-practices skill's `ExcludePunctuation: true` rule.

## Testing

### Jest module mocking — not constructor injection
The service singleton imports the repository singleton. Tests mock the repository module:
```typescript
jest.mock('../repositories/userRepository', () => ({
  userRepository: {
    findAll: jest.fn(), findById: jest.fn(), findByEmail: jest.fn(),
    save: jest.fn(), delete: jest.fn(),
  },
}));
const mockRepo = userRepository as jest.Mocked<typeof userRepository>;
```
**Never** instantiate `new PrismaUserRepository()` in a test — that creates a real Prisma client and tries to connect.

### Test data factories
Each `*.test.ts` defines a `makeX()` helper:
```typescript
const makeUser = (overrides = {}) => ({
  id: 'u1', name: 'Alice', email: 'alice@example.com',
  createdAt: new Date().toISOString(), ...overrides,
});
```
Keep the defaults realistic (UUID-ish ids, valid emails). The `...overrides` pattern lets each test override only what's relevant.

### Run a single test
```bash
npx jest src/services/userService.test.ts          # by file
npx jest -t 'creates a user'                       # by test name (regex)
```

## Health endpoints

`GET /health` and `GET /ready` always return 200 with no DB call. They're liveness/readiness probes, not API health indicators. **Do not add a DB query** — that would create a cascading failure: one slow query takes the whole fleet out of rotation.

DB health is observed via CloudWatch alarms on RDS metrics, not HTTP probes.

## Inter-service communication

When orders-service needs to talk to users-service, use the Service Connect DNS:
```typescript
const usersServiceUrl = process.env.USERS_SERVICE_URL ?? 'http://users-service:3000';
```
- `http://users-service:3000` resolves via Cloud Map namespace `my-platform.local`
- This is **internal** traffic — no ALB hop, no internet round-trip, no per-request charge
- Never hardcode the public ALB URL for inter-service calls

In production, ECS Service Connect handles DNS. Locally via docker-compose, both services are on the same compose network and resolve each other by container name.

## Recurring lessons

1. **`req.body` is the parsed form after `validate()`**, not the raw input. Type-assert with the DTO type from the schema. If a test sends raw input and expects it to survive intact, it's testing the wrong thing — `validate()` strips unknown keys.

2. **Mapper functions (`toUser`, `toOrder`) are the boundary between Prisma's row shape and the domain model.** Adding a column to the DB also requires adding it to the mapper, the model interface, and (probably) the schema. Forgetting the mapper means the new column is silently dropped on the way out.

3. **Don't import from `@prisma/client`** in service code — the project's generated client lives at `../../generated/prisma-client`. Lint rule (if added) should ban the bare-package import.

4. **Tests mock the module, not the class**. `jest.mock('../repositories/userRepository', ...)` — not `new MockUserRepository()`. This is why both `index.ts`'s explicit construction AND the module-level singleton must keep existing.

5. **Race conditions on uniqueness need both pre-check AND catch-on-write.** A single layer is wrong: pre-check alone is racy; catch-on-write alone gives worse UX (the client has to interpret a generic constraint error). Both layers = clean error class plus correctness under concurrency.

6. **Health endpoints stay simple.** Every new "is the DB up?" check on `/health` makes the whole fleet flap when the DB is slow. RDS metrics + CloudWatch alarms are the correct place for DB health monitoring.
