# The db2 pack

IBM Db2 for Linux, UNIX and Windows, 11.5 and 12.1, read with IBM's own CLI driver as a user that has one role and nothing more. Whether the database answers, how it was started, its connections, who waits on whose lock and for how long, deadlocks and lock escalations, its transactions, and its buffer pools. Each tablespace, normal or why not, and its space, and the file systems under it. The transaction log, and what holds it. Its backups and archived logs, from its own history. Its diagnostic log, read through SQL. And HADR: each standby, connected or not, in peer state or not, and how far behind.

1. As the instance owner (or a user with SECADM), in each database to watch, the role and its user. The user is an account of the server's operating system, as Db2 authenticates against it:

   ```sql
   CREATE ROLE VIGIL_MONITOR;
   GRANT CONNECT ON DATABASE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_DATABASE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_INSTANCE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_TRANSACTION_LOG TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_TABLESPACE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_CONTAINER TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_BUFFERPOOL TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_UNIT_OF_WORK TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_APPL_LOCKWAIT TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_HADR TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.PD_GET_DIAG_HIST TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.DB_HISTORY TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.DBCFG TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.ENV_INST_INFO TO ROLE VIGIL_MONITOR;
   GRANT ROLE VIGIL_MONITOR TO USER VIGILMON;
   ```

2. `vigil pack enable db2`, then give Vigil the password, and in `vigil.config` set each job's `DB2_HOST`, `DB2_PORT` and `DB2_DATABASE`.

<!-- grid:start -->
<!-- grid:end -->

<!-- tested:start -->
<!-- tested:end -->
