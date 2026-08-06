SET QUOTED_IDENTIFIER ON
GO
SET ANSI_NULLS ON
GO
SET ANSI_PADDING ON
GO
SET ANSI_WARNINGS ON
GO
SET CONCAT_NULL_YIELDS_NULL ON
GO
SET NUMERIC_ROUNDABORT OFF
GO
SET ARITHABORT ON
GO

IF OBJECT_ID('dbo.Orders',         'U') IS NOT NULL DROP TABLE dbo.Orders;
IF OBJECT_ID('dbo.Customers',      'U') IS NOT NULL DROP TABLE dbo.Customers;
IF OBJECT_ID('dbo.OrderSummary',   'U') IS NOT NULL DROP TABLE dbo.OrderSummary;
GO

CREATE TABLE dbo.Customers (
    CustomerID   INT          NOT NULL PRIMARY KEY,
    CustomerName VARCHAR(100) NOT NULL,
    Region       CHAR(2)      NOT NULL,
    CreditLimit  MONEY        NOT NULL DEFAULT 0,
    CreatedDate  DATETIME     NOT NULL DEFAULT GETDATE()
);

CREATE TABLE dbo.Orders (
    OrderID      INT          NOT NULL PRIMARY KEY IDENTITY(1,1),
    CustomerID   INT          NOT NULL REFERENCES dbo.Customers(CustomerID),
    OrderDate    DATETIME     NOT NULL DEFAULT GETDATE(),
    TotalAmount  MONEY        NOT NULL DEFAULT 0,
    Status       VARCHAR(20)  NOT NULL DEFAULT 'OPEN',
    Notes        VARCHAR(MAX)     NULL
);

CREATE TABLE dbo.OrderSummary (
    Region       CHAR(2)  NOT NULL,
    OrderCount   INT      NOT NULL DEFAULT 0,
    TotalRevenue MONEY    NOT NULL DEFAULT 0
);

CREATE NONCLUSTERED INDEX IX_Orders_CustomerID ON dbo.Orders (CustomerID);
CREATE NONCLUSTERED INDEX IX_Orders_Status     ON dbo.Orders (Status, OrderDate);
GO

CREATE OR ALTER PROCEDURE dbo.usp_CompassTest
    @CustomerID     INT           = NULL,
    @Region         CHAR(2)       = NULL,
    @StartDate      DATETIME      = NULL,
    @EndDate        DATETIME      = NULL,
    @Debug          BIT           = 0
WITH RECOMPILE
AS
BEGIN

    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET IMPLICIT_TRANSACTIONS OFF;

    DECLARE @OldStyleError INT;
    DECLARE @GotoTriggered BIT = 0;

    IF OBJECT_ID('tempdb..##GlobalOrderStaging') IS NOT NULL
        DROP TABLE ##GlobalOrderStaging;

    CREATE TABLE ##GlobalOrderStaging (
        OrderID     INT,
        CustomerID  INT,
        TotalAmount MONEY
    );

    SELECT
        o.OrderID,
        o.CustomerID,
        o.TotalAmount,
        o.Status
    INTO #LocalOrderStaging
    FROM dbo.Orders o
    WHERE o.Status = 'OPEN'
    OPTION (RECOMPILE);

    SELECT * FROM dbo.Customers;

    SELECT TOP 10 * FROM dbo.Orders;

    SELECT o.OrderID, o.TotalAmount
    FROM   dbo.Orders o
    WHERE  YEAR(o.OrderDate) = 2025
      AND  LEFT(o.Status, 4) = 'OPEN';


    SELECT o.OrderID
    FROM   dbo.Orders o
    WHERE  o.CustomerID = '42';

    SELECT o.OrderID, o.TotalAmount
    FROM   dbo.Orders o WITH (INDEX(IX_Orders_Status))
    WHERE  o.Status = 'CLOSED';

    SELECT o.OrderID
    FROM   dbo.Orders o WITH (FORCESEEK)
    WHERE  o.CustomerID = @CustomerID;

    SELECT o.OrderID
    FROM   dbo.Orders o WITH (FORCESCAN)
    WHERE  o.TotalAmount > 100;

    SELECT c.CustomerName, o.TotalAmount
    FROM   dbo.Customers c WITH (NOLOCK)
    JOIN   dbo.Orders    o WITH (NOLOCK)
        ON c.CustomerID = o.CustomerID;

    SELECT o.OrderID
    FROM   dbo.Orders o WITH (ROWLOCK, UPDLOCK)
    WHERE  o.Status = 'OPEN';

    SELECT o.OrderID
    FROM   dbo.Orders o WITH (TABLOCK)
    WHERE  o.TotalAmount > 500;

    DECLARE @CurOrderID     INT;
    DECLARE @CurAmount      MONEY;
    DECLARE @RunningTotal   MONEY = 0;

    DECLARE cur_Orders CURSOR
        LOCAL FAST_FORWARD
    FOR
        SELECT OrderID, TotalAmount
        FROM   dbo.Orders
        WHERE  Status = 'OPEN'
        ORDER  BY OrderDate;

    OPEN cur_Orders;
    FETCH NEXT FROM cur_Orders INTO @CurOrderID, @CurAmount;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @RunningTotal = @RunningTotal + @CurAmount;

        IF @Debug = 1
            WAITFOR DELAY '00:00:00.010';  -- [CAT-24]

        FETCH NEXT FROM cur_Orders INTO @CurOrderID, @CurAmount;
    END

    CLOSE cur_Orders;
    DEALLOCATE cur_Orders;

    DECLARE cur_Scroll CURSOR
        LOCAL SCROLL
    FOR
        SELECT CustomerID, CustomerName FROM dbo.Customers;

    OPEN cur_Scroll;
    FETCH LAST FROM cur_Scroll INTO @CustomerID, @Region;
    CLOSE cur_Scroll;
    DEALLOCATE cur_Scroll;

    DECLARE @DynamicSQL  NVARCHAR(MAX);
    DECLARE @FilterValue VARCHAR(20) = 'OPEN';

    SET @DynamicSQL = 'SELECT OrderID, TotalAmount FROM dbo.Orders WHERE Status = '''
                      + @FilterValue + '''';
    EXEC (@DynamicSQL);              -- [CAT-05a]

    SET @DynamicSQL = N'SELECT OrderID, TotalAmount
                        FROM   dbo.Orders
                        WHERE  Status       = @Status
                          AND  (@CustID IS NULL OR CustomerID = @CustID)';

    EXEC sp_executesql
        @DynamicSQL,
        N'@Status VARCHAR(20), @CustID INT',
        @Status = 'OPEN',
        @CustID = @CustomerID;

    SELECT CustomerID, CustomerName
    FROM   dbo.Customers
    FOR XML AUTO, ELEMENTS;

    SELECT CustomerID, CustomerName
    FROM   dbo.Customers
    FOR JSON PATH;

    SELECT *
    FROM (
        SELECT Region, TotalAmount FROM dbo.Orders o
        JOIN   dbo.Customers c ON c.CustomerID = o.CustomerID
    ) src
    PIVOT (
        SUM(TotalAmount)
        FOR Region IN ([NE],[SE],[MW],[WE])
    ) pvt;

    MERGE dbo.OrderSummary AS tgt
    USING (
        SELECT c.Region,
               COUNT(*)    AS OrderCount,
               SUM(o.TotalAmount) AS TotalRevenue
        FROM   dbo.Orders o
        JOIN   dbo.Customers c ON c.CustomerID = o.CustomerID
        GROUP  BY c.Region
    ) AS src (Region, OrderCount, TotalRevenue)
    ON tgt.Region = src.Region
    WHEN MATCHED THEN
        UPDATE SET tgt.OrderCount   = src.OrderCount,
                   tgt.TotalRevenue = src.TotalRevenue
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (Region, OrderCount, TotalRevenue)
        VALUES (src.Region, src.OrderCount, src.TotalRevenue)
    WHEN NOT MATCHED BY SOURCE THEN
        DELETE;

    DECLARE @DeletedOrders TABLE (OrderID INT, TotalAmount MONEY);

    DELETE FROM dbo.Orders
    OUTPUT deleted.OrderID, deleted.TotalAmount
    INTO   @DeletedOrders
    WHERE  Status = 'CANCELLED';

    UPDATE o
    SET    o.Status = 'REVIEWED'
    FROM   dbo.Orders    o
    JOIN   dbo.Customers c ON c.CustomerID = o.CustomerID
    WHERE  c.Region = @Region;


    SELECT @OldStyleError = @@ERROR;

    IF @OldStyleError <> 0
    BEGIN
        RAISERROR('Legacy error handling detected: %d', 16, 1, @OldStyleError);
        GOTO CleanupLabel;
    END

    BEGIN TRY

        DECLARE @Zero INT = 0;
        SELECT 1 / @Zero;
    END TRY
    BEGIN CATCH
        DECLARE @ErrMsg  NVARCHAR(2048) = ERROR_MESSAGE();
        DECLARE @ErrSev  INT            = ERROR_SEVERITY();
        DECLARE @ErrStat INT            = ERROR_STATE();

        RAISERROR(@ErrMsg, @ErrSev, @ErrStat);
    END CATCH

    SELECT
        c.CustomerID,
        c.CustomerName,
        (SELECT COUNT(*)
         FROM   dbo.Orders o
         WHERE  o.CustomerID = c.CustomerID
           AND  o.Status = 'OPEN') AS OpenOrderCount
    FROM dbo.Customers c;

    SET ROWCOUNT 100;
    SELECT OrderID FROM dbo.Orders;
    SET ROWCOUNT 0;

    CleanupLabel:
        IF OBJECT_ID('tempdb..##GlobalOrderStaging') IS NOT NULL
            DROP TABLE ##GlobalOrderStaging;

        IF OBJECT_ID('tempdb..#LocalOrderStaging') IS NOT NULL
            DROP TABLE #LocalOrderStaging;

END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_CompassTest_Impersonated
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SELECT 'Running as owner' AS ExecutionContext;
END;
GO

INSERT INTO dbo.Customers (CustomerID, CustomerName, Region, CreditLimit)
VALUES (1, 'Acme Corp',    'NE', 10000),
       (2, 'Globex Ltd',   'SE', 25000),
       (3, 'Initech',      'MW',  5000);

INSERT INTO dbo.Orders (CustomerID, TotalAmount, Status)
VALUES (1,  250.00, 'OPEN'),
       (1, 1200.00, 'CLOSED'),
       (2,  875.50, 'OPEN'),
       (3,   42.00, 'CANCELLED');
GO

EXEC dbo.usp_CompassTest @Debug = 0;
GO