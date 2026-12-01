-- ISJSON type options in stored CHECK definitions, including an actual column named value.
-- @step setup
CREATE TABLE dbo.docs (
  [valueJson] nvarchar(max), [value] nvarchar(max),
  CONSTRAINT ck_value CHECK (ISJSON([valueJson], value) = 1),
  CONSTRAINT ck_array CHECK (ISJSON([value], [aRrAy]) = 1),
  CONSTRAINT ck_object CHECK (ISJSON([value], OBJECT) = 1),
  CONSTRAINT ck_scalar CHECK (ISJSON([value], scalar) = 1),
  CONSTRAINT ck_default CHECK (ISJSON([value]) = 1)
);
-- @step batch
SELECT name, definition FROM sys.check_constraints ORDER BY name;
