# MT Monitor

Dashboard en vivo de tus cuentas MetaTrader 5.

- **Luz roja:** Algo Trading desactivado, o la cuenta lleva más de 2 minutos sin enviar datos.
- **Luz amarilla:** Algo Trading activo, pero sin conexión con el bróker o con algún EA sin cargar.
- **Luz verde:** todo bien.
- **Gráfico de cada cuenta:** pulsando la mini curva de una tarjeta se abre la curva desde la primera operación, con drawdowns, periodos 1M/3M/6M/1A/Todo y las últimas 10 operaciones cerradas.
- **Novedades:** cada día a las 8:00 (hora de Madrid), un aviso por cada cuenta que cerró más de +500 (en su moneda) en las 24 h anteriores. Se quedan en la bandeja hasta que pulsas "Leído".

## Cómo funciona

```
MetaTrader 5 (EA MTMonitor.mq5)  --cada 30 s-->  Supabase (base de datos)  <--cada 10 s--  Dashboard (GitHub Pages)
```

- `index.html`: el dashboard, una sola página con login.
- `supabase/schema.sql`: tablas, seguridad y funciones. La clave secreta de los EAs y tu email **no** están en este repo.
- `supabase/02_historial.sql`: curva histórica de balance y últimas 10 operaciones (MT Monitor 1.10).
- `ea/MTMonitor.mq5`: el EA para MetaTrader 5.

## Seguridad

- La clave `sb_publishable_...` de `index.html` es pública por diseño.
- Para **leer** hace falta iniciar sesión con un email que esté en `private.admins`.
- Para **escribir** hace falta la clave secreta de los EAs, que solo está en tus MetaTrader. La base de datos guarda únicamente su huella SHA-256.

## Cambiar el umbral de +500 o la hora del informe

En Supabase > SQL Editor:

```sql
update private.config set value = '750' where key = 'profit_threshold';
update private.config set value = '8'   where key = 'day_start_hour';   -- y el mismo valor en InpHoraDia del EA
```

## Añadir otro email con acceso

```sql
insert into private.admins (email) values ('otro@email.com');
```
