-- SQL Server accepts the max-length Buffer requests sent by tedious 20.4.3.
-- With tedious 20.3.3 these same bindings produced error 4002 and rolled
-- back the transaction. Zero-length variable-width metadata still produces
-- error 8016. Check the session and transaction state after each request.
-- @step batch
SELECT 1 AS before_;
-- @step rpc
-- @param @b varbinary('max') = "beef"
SELECT @b AS b
-- @step batch
SELECT @@TRANCOUNT AS tc, 2 AS after_;
-- @step rpc
-- @param @a int = 5
-- @param @b varbinary('max') = "beef"
-- @param @c int = 7
SELECT @a AS a, @b AS b, @c AS c
-- @step rpc
-- @param @b varbinary = ""
SELECT @b AS b
-- @step rpc
-- @param @b varbinary('max') = ""
SELECT DATALENGTH(@b) AS b
-- @step rpc
-- @param @b varchar(0) = ""
SELECT @b AS b
-- @step rpc
-- @param @b nvarchar(0) = ""
SELECT @b AS b
-- @step rpc
-- @param @b binary(0) = ""
SELECT @b AS b
-- @step rpc
-- @param @a int = 1
-- @param @b varbinary(0) = ""
SELECT @b AS b
-- @step batch
BEGIN TRAN;
-- @step rpc
-- @param @b varbinary('max') = "beef"
SELECT @b AS b
-- @step batch
SELECT @@TRANCOUNT AS tc;
BEGIN TRAN;
-- @step rpc
-- @param @b varbinary = ""
SELECT @b AS b
-- @step batch
SELECT @@TRANCOUNT AS tc;
