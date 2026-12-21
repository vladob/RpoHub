SET XACT_ABORT ON;

BEGIN TRY
	BEGIN TRANSACTION;

	-- Core can mark an unchanged observation complete for both stages.
	IF COL_LENGTH(N'raw.SourceRecord', N'LegalLifecycleNormalizedAtUtc') IS NULL
		ALTER TABLE [raw].[SourceRecord] ADD [LegalLifecycleNormalizedAtUtc] datetime2(3) NULL;

	IF OBJECT_ID(N'[registry].[SubjectName]', N'U') IS NULL
	BEGIN
		CREATE TABLE [registry].[SubjectName]
		(
			[Id]						bigint IDENTITY(1,1)	NOT NULL CONSTRAINT [PK_SubjectName] PRIMARY KEY,
			[SubjectId]				uniqueidentifier		NOT NULL CONSTRAINT [FK_SubjectName_Subject] REFERENCES [registry].[Subject] ([Id]),
			[NameValue]				nvarchar(1000)			NOT NULL,
			[SourceCode]				varchar(30)				NOT NULL,
			[ValidFrom]				date					NULL,
			[ValidTo]				date					NULL,
			[FirstObservedAtUtc]		datetime2(3)			NOT NULL CONSTRAINT [DF_SubjectName_First] DEFAULT SYSUTCDATETIME(),
			[LastObservedAtUtc]		datetime2(3)			NOT NULL CONSTRAINT [DF_SubjectName_Last] DEFAULT SYSUTCDATETIME(),
			[NameHash] AS CONVERT(binary(32), HASHBYTES('SHA2_256', CONVERT(varbinary(max), [NameValue]))) PERSISTED
		);

		CREATE UNIQUE INDEX [UX_SubjectName_Attribution]
			ON [registry].[SubjectName] ([SubjectId], [SourceCode], [NameHash], [ValidFrom], [ValidTo]);

		CREATE INDEX [IX_SubjectName_Current]
			ON [registry].[SubjectName] ([SubjectId], [ValidTo], [ValidFrom])
			INCLUDE ([NameValue], [SourceCode]);
	END;

	IF EXISTS
	(
		SELECT 1
		FROM [sys].[check_constraints]
		WHERE [parent_object_id] = OBJECT_ID(N'[registry].[SubjectIdentifier]')
		  AND [name] = N'CK_SubjectIdentifier_Validity'
	)
	BEGIN
		ALTER TABLE [registry].[SubjectIdentifier]
		DROP CONSTRAINT [CK_SubjectIdentifier_Validity];
	END;

	IF EXISTS
	(
		SELECT 1
		FROM [sys].[check_constraints]
		WHERE [parent_object_id] = OBJECT_ID(N'[registry].[SubjectName]')
		  AND [name] = N'CK_SubjectName_Validity'
	)
	BEGIN
		ALTER TABLE [registry].[SubjectName]
		DROP CONSTRAINT [CK_SubjectName_Validity];
	END;

	IF NOT EXISTS
	(
		SELECT 1
		FROM [sys].[indexes] AS [index]
		INNER JOIN [sys].[index_columns] AS [indexColumn]
			ON [indexColumn].[object_id] = [index].[object_id]
		   AND [indexColumn].[index_id] = [index].[index_id]
		INNER JOIN [sys].[columns] AS [column]
			ON [column].[object_id] = [indexColumn].[object_id]
		   AND [column].[column_id] = [indexColumn].[column_id]
		WHERE [index].[object_id] = OBJECT_ID(N'[registry].[SubjectIdentifier]')
		  AND [index].[name] = N'UQ_SubjectIdentifier_Attribution'
		  AND [column].[name] = N'ValidTo'
		  AND [indexColumn].[is_included_column] = 0
	)
	BEGIN
		IF EXISTS
		(
			SELECT 1
			FROM [sys].[key_constraints]
			WHERE [parent_object_id] = OBJECT_ID(N'[registry].[SubjectIdentifier]')
			  AND [name] = N'UQ_SubjectIdentifier_Attribution'
		)
		BEGIN
			ALTER TABLE [registry].[SubjectIdentifier]
			DROP CONSTRAINT [UQ_SubjectIdentifier_Attribution];
		END;

		ALTER TABLE [registry].[SubjectIdentifier]
		ADD CONSTRAINT [UQ_SubjectIdentifier_Attribution]
			UNIQUE ([SubjectId], [IdentifierTypeCode], [IdentifierValue], [SourceCode], [ValidFrom], [ValidTo]);
	END;

	IF NOT EXISTS
	(
		SELECT 1
		FROM [sys].[indexes] AS [index]
		INNER JOIN [sys].[index_columns] AS [indexColumn]
			ON [indexColumn].[object_id] = [index].[object_id]
		   AND [indexColumn].[index_id] = [index].[index_id]
		INNER JOIN [sys].[columns] AS [column]
			ON [column].[object_id] = [indexColumn].[object_id]
		   AND [column].[column_id] = [indexColumn].[column_id]
		WHERE [index].[object_id] = OBJECT_ID(N'[registry].[SubjectName]')
		  AND [index].[name] = N'UX_SubjectName_Attribution'
		  AND [column].[name] = N'ValidTo'
		  AND [indexColumn].[is_included_column] = 0
	)
	BEGIN
		IF EXISTS
		(
			SELECT 1
			FROM [sys].[indexes]
			WHERE [object_id] = OBJECT_ID(N'[registry].[SubjectName]')
			  AND [name] = N'UX_SubjectName_Attribution'
		)
		BEGIN
			DROP INDEX [UX_SubjectName_Attribution]
				ON [registry].[SubjectName];
		END;

		CREATE UNIQUE INDEX [UX_SubjectName_Attribution]
			ON [registry].[SubjectName] ([SubjectId], [SourceCode], [NameHash], [ValidFrom], [ValidTo]);
	END;

	COMMIT TRANSACTION;
END TRY
BEGIN CATCH
	IF @@TRANCOUNT > 0
		ROLLBACK TRANSACTION;

	THROW;
END CATCH;
GO

CREATE OR ALTER PROCEDURE [etl].[NormalizeRpoCoreBatch]
	@BatchSize int = 5000
AS
BEGIN
	SET NOCOUNT ON;
	SET XACT_ABORT ON;
	SET TRANSACTION ISOLATION LEVEL READ COMMITTED;

	IF @BatchSize < 1 OR @BatchSize > 20000
		THROW 51005, 'Batch size must be between 1 and 20000.', 1;

	DECLARE @NormalizedRecords int = 0;
	DECLARE @InsertedSubjects int = 0;
	DECLARE @InsertedIdentifiers int = 0;
	DECLARE @InsertedNames int = 0;

	BEGIN TRY
		BEGIN TRANSACTION;

		DECLARE @LockResult int;
		EXEC @LockResult = [sys].[sp_getapplock]
			@Resource = N'RpoHub:RPO:CoreNormalization',
			@LockMode = N'Exclusive',
			@LockOwner = N'Transaction',
			@LockTimeout = 0;

		IF @LockResult < 0
		BEGIN
			ROLLBACK TRANSACTION;
			SELECT
				CAST(0 AS int) AS [NormalizedRecords],
				CAST(0 AS int) AS [InsertedSubjects],
				CAST(0 AS int) AS [InsertedIdentifiers],
				CAST(0 AS int) AS [InsertedNames],
				CAST(1 AS bit) AS [LockUnavailable];
			RETURN;
		END;

		IF NOT EXISTS
		(
			SELECT 1
			FROM [etl].[ImportBatch]
			WHERE [SourceCode] = 'RPO'
			  AND [BatchKind] = 'Initialization'
			  AND [Status] = 'Completed'
		)
		BEGIN
			COMMIT TRANSACTION;
			SELECT
				CAST(0 AS int) AS [NormalizedRecords],
				CAST(0 AS int) AS [InsertedSubjects],
				CAST(0 AS int) AS [InsertedIdentifiers],
				CAST(0 AS int) AS [InsertedNames],
				CAST(0 AS bit) AS [LockUnavailable];
			RETURN;
		END;

		CREATE TABLE [#Pending]
		(
			[RawRecordId]		bigint			NOT NULL CONSTRAINT [PK_Pending] PRIMARY KEY,
			[SourceEntityId]	varchar(100) COLLATE DATABASE_DEFAULT NOT NULL,
			[JsonData]			varchar(max) COLLATE Latin1_General_100_BIN2_UTF8 NOT NULL,
			[DisplayName]		nvarchar(1000)	NULL
		);

		INSERT INTO [#Pending]
			([RawRecordId], [SourceEntityId], [JsonData], [DisplayName])
		SELECT TOP (@BatchSize)
			[raw].[Id],
			[raw].[SourceEntityId],
			[raw].[JsonData],
			[displayName].[NameValue]
		FROM [raw].[SourceRecord] AS [raw] WITH (UPDLOCK, ROWLOCK)
		OUTER APPLY
		(
			SELECT TOP (1)
				CONVERT(nvarchar(1000), JSON_VALUE([name].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [NameValue]
			FROM OPENJSON([raw].[JsonData], '$.fullNames') AS [name]
			WHERE NULLIF(JSON_VALUE([name].[value], '$.value') COLLATE DATABASE_DEFAULT, '') IS NOT NULL
			ORDER BY
				CASE WHEN JSON_VALUE([name].[value], '$.validTo') IS NULL THEN 0 ELSE 1 END,
				TRY_CONVERT(date, JSON_VALUE([name].[value], '$.validFrom')) DESC,
				[name].[key] DESC
		) AS [displayName]
		WHERE [raw].[SourceCode] = 'RPO'
		  AND [raw].[NormalizedAtUtc] IS NULL
		  AND EXISTS (SELECT 1 FROM [etl].[ImportFile] f
		              WHERE f.Id = [raw].[ImportFileId] AND f.Status = 'Imported')
		ORDER BY [raw].[Id];

		IF NOT EXISTS (SELECT 1 FROM [#Pending])
		BEGIN
			COMMIT TRANSACTION;
			SELECT
				CAST(0 AS int) AS [NormalizedRecords],
				CAST(0 AS int) AS [InsertedSubjects],
				CAST(0 AS int) AS [InsertedIdentifiers],
				CAST(0 AS int) AS [InsertedNames],
				CAST(0 AS bit) AS [LockUnavailable];
			RETURN;
		END;

		CREATE TABLE [#SubjectMap]
		(
			[RawRecordId]		bigint			NOT NULL CONSTRAINT [PK_SubjectMap] PRIMARY KEY,
			[SourceEntityId]	varchar(100) COLLATE DATABASE_DEFAULT NOT NULL,
			[SubjectId]			uniqueidentifier NOT NULL
		);

		INSERT INTO [#SubjectMap]
			([RawRecordId], [SourceEntityId], [SubjectId])
		SELECT
			[pending].[RawRecordId],
			[pending].[SourceEntityId],
			[source].[SubjectId]
		FROM [#Pending] AS [pending]
		INNER JOIN [registry].[SourceRecord] AS [source]
			ON [source].[SourceCode] = 'RPO'
		   AND [source].[SourceEntityId] = [pending].[SourceEntityId]
		WHERE [source].[SubjectId] IS NOT NULL;

		-- Before inserting new subjects, #SubjectMap only holds existing ones.
		DECLARE @Repeated int = 0;
		IF EXISTS (SELECT 1 FROM #SubjectMap)
		BEGIN
			-- A repeat advances the pointer without duplicating quality observations.
			DECLARE @Unchanged TABLE (RawRecordId bigint PRIMARY KEY);
			INSERT @Unchanged
			SELECT m.RawRecordId
			FROM #SubjectMap m
			JOIN registry.SourceRecord s ON s.SourceCode = 'RPO' AND s.SourceEntityId = m.SourceEntityId
			JOIN raw.SourceRecord previous ON previous.Id = s.CurrentRawRecordId
			JOIN raw.SourceRecord incoming ON incoming.Id = m.RawRecordId
			WHERE previous.ContentHash = incoming.ContentHash AND previous.LegalLifecycleNormalizedAtUtc IS NOT NULL;

			UPDATE s SET CurrentRawRecordId = u.RawRecordId, IsCurrent = 1
			FROM registry.SourceRecord s
			JOIN #SubjectMap m ON m.SourceEntityId = s.SourceEntityId
			JOIN @Unchanged u ON u.RawRecordId = m.RawRecordId
			WHERE s.SourceCode = 'RPO';

			UPDATE r SET NormalizedAtUtc = SYSUTCDATETIME(), LegalLifecycleNormalizedAtUtc = SYSUTCDATETIME()
			FROM raw.SourceRecord r JOIN @Unchanged u ON u.RawRecordId = r.Id;
			SET @Repeated = @@ROWCOUNT;
			DELETE m FROM #SubjectMap m JOIN @Unchanged u ON u.RawRecordId = m.RawRecordId;
			DELETE p FROM #Pending p JOIN @Unchanged u ON u.RawRecordId = p.RawRecordId;

			-- Replace only the changed subjects' RPO projections. Each entity
			-- carries its complete source history, including corrected intervals.
			DELETE i FROM registry.SubjectIdentifier i JOIN #SubjectMap m ON m.SubjectId = i.SubjectId
			WHERE i.SourceCode = 'RPO' AND i.IdentifierTypeCode = 'ICO';
			DELETE n FROM registry.SubjectName n JOIN #SubjectMap m ON m.SubjectId = n.SubjectId
			WHERE n.SourceCode = 'RPO';
		END;

		MERGE [registry].[Subject] AS [target]
		USING
		(
			SELECT
				[pending].[RawRecordId],
				[pending].[SourceEntityId],
				[pending].[DisplayName]
			FROM [#Pending] AS [pending]
			WHERE NOT EXISTS
			(
				SELECT 1
				FROM [#SubjectMap] AS [mapped]
				WHERE [mapped].[RawRecordId] = [pending].[RawRecordId]
			)
		) AS [source]
		ON 1 = 0
		WHEN NOT MATCHED THEN
			INSERT ([DisplayName])
			VALUES ([source].[DisplayName])
		OUTPUT
			[source].[RawRecordId],
			[source].[SourceEntityId],
			[inserted].[Id]
		INTO [#SubjectMap]
			([RawRecordId], [SourceEntityId], [SubjectId]);

		SET @InsertedSubjects = @@ROWCOUNT;

		MERGE [registry].[SourceRecord] WITH (HOLDLOCK) AS [target]
		USING [#SubjectMap] AS [source]
		   ON [target].[SourceCode] = 'RPO'
		  AND [target].[SourceEntityId] = [source].[SourceEntityId]
		WHEN MATCHED THEN
			UPDATE SET
				[SubjectId] = COALESCE([target].[SubjectId], [source].[SubjectId]),
				[CurrentRawRecordId] = [source].[RawRecordId],
				[IsCurrent] = 1
		WHEN NOT MATCHED THEN
			INSERT ([SourceCode], [SourceEntityId], [SubjectId], [CurrentRawRecordId], [IsCurrent])
			VALUES ('RPO', [source].[SourceEntityId], [source].[SubjectId], [source].[RawRecordId], 1);

		UPDATE [subject]
		SET
			[DisplayName] = [pending].[DisplayName],
			[UpdatedAtUtc] = SYSUTCDATETIME()
		FROM [registry].[Subject] AS [subject]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[SubjectId] = [subject].[Id]
		INNER JOIN [#Pending] AS [pending]
			ON [pending].[RawRecordId] = [mapped].[RawRecordId]
		WHERE [pending].[DisplayName] IS NOT NULL OR [subject].[DisplayName] IS NOT NULL;

		INSERT INTO [registry].[SubjectIdentifier]
			([SubjectId], [IdentifierTypeCode], [IdentifierValue], [SourceCode], [ValidFrom], [ValidTo], [IsVerified])
		SELECT DISTINCT
			[mapped].[SubjectId],
			'SOURCE_ENTITY_ID',
			CONVERT(nvarchar(100), [mapped].[SourceEntityId]),
			'RPO',
			NULL,
			NULL,
			1
		FROM [#SubjectMap] AS [mapped]
		WHERE NOT EXISTS
		(
			SELECT 1
			FROM [registry].[SubjectIdentifier] AS [existing]
			WHERE [existing].[SubjectId] = [mapped].[SubjectId]
			  AND [existing].[IdentifierTypeCode] = 'SOURCE_ENTITY_ID'
			  AND [existing].[IdentifierValue] = CONVERT(nvarchar(100), [mapped].[SourceEntityId])
			  AND [existing].[SourceCode] = 'RPO'
			  AND [existing].[ValidFrom] IS NULL
		);

		SET @InsertedIdentifiers = @@ROWCOUNT;

		INSERT INTO [registry].[DataQualityObservation]
			([SourceCode], [SourceEntityId], [SubjectId], [RuleCode], [Severity], [Details])
		SELECT
			'RPO',
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			'RPO_IDENTIFIER_REVERSED_VALIDITY',
			'Warning',
			CONVERT
			(
				nvarchar(4000),
				CONCAT
				(
					N'IČO ',
					[identifier].[IdentifierValue],
					N' has ValidFrom ',
					CONVERT(nvarchar(10), [identifier].[ValidFrom], 23),
					N' after ValidTo ',
					CONVERT(nvarchar(10), [identifier].[ValidTo], 23),
					N'. Source values were preserved.'
				)
			)
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.identifiers') AS [jsonIdentifier]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(100), JSON_VALUE([jsonIdentifier].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [IdentifierValue],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validTo')) AS [ValidTo]
		) AS [identifier]
		WHERE [identifier].[ValidFrom] IS NOT NULL
		  AND [identifier].[ValidTo] IS NOT NULL
		  AND [identifier].[ValidTo] < [identifier].[ValidFrom];

		INSERT INTO [registry].[DataQualityObservation]
			([SourceCode], [SourceEntityId], [SubjectId], [RuleCode], [Severity], [Details])
		SELECT
			'RPO',
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			'RPO_IDENTIFIER_CONFLICTING_VALID_TO',
			'Warning',
			CONVERT
			(
				nvarchar(4000),
				CONCAT
				(
					N'IČO ',
					[identifier].[IdentifierValue],
					N' has multiple ValidTo values for ValidFrom ',
					COALESCE(CONVERT(nvarchar(10), [identifier].[ValidFrom], 23), N'<NULL>'),
					N'. All distinct source intervals were preserved.'
				)
			)
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.identifiers') AS [jsonIdentifier]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(100), JSON_VALUE([jsonIdentifier].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [IdentifierValue],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validTo')) AS [ValidTo]
		) AS [identifier]
		WHERE NULLIF([identifier].[IdentifierValue], '') IS NOT NULL
		GROUP BY
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			[identifier].[IdentifierValue],
			[identifier].[ValidFrom]
		HAVING COUNT
		(
			DISTINCT COALESCE(CONVERT(varchar(10), [identifier].[ValidTo], 23), '<NULL>')
		) > 1;

		INSERT INTO [registry].[SubjectIdentifier]
			([SubjectId], [IdentifierTypeCode], [IdentifierValue], [SourceCode], [ValidFrom], [ValidTo], [IsVerified])
		SELECT DISTINCT
			[mapped].[SubjectId],
			'ICO',
			[identifier].[IdentifierValue],
			'RPO',
			[identifier].[ValidFrom],
			[identifier].[ValidTo],
			1
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.identifiers') AS [jsonIdentifier]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(100), JSON_VALUE([jsonIdentifier].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [IdentifierValue],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonIdentifier].[value], '$.validTo')) AS [ValidTo]
		) AS [identifier]
		WHERE NULLIF([identifier].[IdentifierValue], '') IS NOT NULL
		  AND NOT EXISTS
		(
			SELECT 1
			FROM [registry].[SubjectIdentifier] AS [existing]
			WHERE [existing].[SubjectId] = [mapped].[SubjectId]
			  AND [existing].[IdentifierTypeCode] = 'ICO'
			  AND [existing].[IdentifierValue] = [identifier].[IdentifierValue]
			  AND [existing].[SourceCode] = 'RPO'
			  AND
			  (
				[existing].[ValidFrom] = [identifier].[ValidFrom]
				OR ([existing].[ValidFrom] IS NULL AND [identifier].[ValidFrom] IS NULL)
			  )
			  AND
			  (
				[existing].[ValidTo] = [identifier].[ValidTo]
				OR ([existing].[ValidTo] IS NULL AND [identifier].[ValidTo] IS NULL)
			  )
		);

		SET @InsertedIdentifiers += @@ROWCOUNT;

		INSERT INTO [registry].[DataQualityObservation]
			([SourceCode], [SourceEntityId], [SubjectId], [RuleCode], [Severity], [Details])
		SELECT
			'RPO',
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			'RPO_NAME_REVERSED_VALIDITY',
			'Warning',
			CONVERT
			(
				nvarchar(4000),
				CONCAT
				(
					N'Name "',
					[name].[NameValue],
					N'" has ValidFrom ',
					CONVERT(nvarchar(10), [name].[ValidFrom], 23),
					N' after ValidTo ',
					CONVERT(nvarchar(10), [name].[ValidTo], 23),
					N'. Source values were preserved.'
				)
			)
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.fullNames') AS [jsonName]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(1000), JSON_VALUE([jsonName].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [NameValue],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validTo')) AS [ValidTo]
		) AS [name]
		WHERE [name].[ValidFrom] IS NOT NULL
		  AND [name].[ValidTo] IS NOT NULL
		  AND [name].[ValidTo] < [name].[ValidFrom];

		INSERT INTO [registry].[DataQualityObservation]
			([SourceCode], [SourceEntityId], [SubjectId], [RuleCode], [Severity], [Details])
		SELECT
			'RPO',
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			'RPO_NAME_CONFLICTING_VALID_TO',
			'Warning',
			CONVERT
			(
				nvarchar(4000),
				CONCAT
				(
					N'Name "',
					[name].[NameValue],
					N'" has multiple ValidTo values for ValidFrom ',
					COALESCE(CONVERT(nvarchar(10), [name].[ValidFrom], 23), N'<NULL>'),
					N'. All distinct source intervals were preserved.'
				)
			)
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.fullNames') AS [jsonName]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(1000), JSON_VALUE([jsonName].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [NameValue],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validTo')) AS [ValidTo]
		) AS [name]
		WHERE NULLIF([name].[NameValue], '') IS NOT NULL
		GROUP BY
			[pending].[SourceEntityId],
			[mapped].[SubjectId],
			[name].[NameValue],
			[name].[ValidFrom]
		HAVING COUNT
		(
			DISTINCT COALESCE(CONVERT(varchar(10), [name].[ValidTo], 23), '<NULL>')
		) > 1;

		INSERT INTO [registry].[SubjectName]
			([SubjectId], [NameValue], [SourceCode], [ValidFrom], [ValidTo])
		SELECT DISTINCT
			[mapped].[SubjectId],
			[name].[NameValue],
			'RPO',
			[name].[ValidFrom],
			[name].[ValidTo]
		FROM [#Pending] AS [pending]
		INNER JOIN [#SubjectMap] AS [mapped]
			ON [mapped].[RawRecordId] = [pending].[RawRecordId]
		CROSS APPLY OPENJSON([pending].[JsonData], '$.fullNames') AS [jsonName]
		CROSS APPLY
		(
			SELECT
				CONVERT(nvarchar(1000), JSON_VALUE([jsonName].[value], '$.value')) COLLATE DATABASE_DEFAULT AS [NameValue],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validFrom')) AS [ValidFrom],
				TRY_CONVERT(date, JSON_VALUE([jsonName].[value], '$.validTo')) AS [ValidTo]
		) AS [name]
		WHERE NULLIF([name].[NameValue], '') IS NOT NULL
		  AND NOT EXISTS
		(
			SELECT 1
			FROM [registry].[SubjectName] AS [existing]
			WHERE [existing].[SubjectId] = [mapped].[SubjectId]
			  AND [existing].[SourceCode] = 'RPO'
			  AND [existing].[NameHash] = CONVERT(binary(32), HASHBYTES('SHA2_256', CONVERT(varbinary(max), [name].[NameValue])))
			  AND
			  (
				[existing].[ValidFrom] = [name].[ValidFrom]
				OR ([existing].[ValidFrom] IS NULL AND [name].[ValidFrom] IS NULL)
			  )
			  AND
			  (
				[existing].[ValidTo] = [name].[ValidTo]
				OR ([existing].[ValidTo] IS NULL AND [name].[ValidTo] IS NULL)
			  )
		);

		SET @InsertedNames = @@ROWCOUNT;

		UPDATE [raw]
		SET [NormalizedAtUtc] = SYSUTCDATETIME()
		FROM [raw].[SourceRecord] AS [raw]
		INNER JOIN [#Pending] AS [pending]
			ON [pending].[RawRecordId] = [raw].[Id];

		SET @NormalizedRecords = @@ROWCOUNT + @Repeated;

		COMMIT TRANSACTION;

		SELECT
			@NormalizedRecords AS [NormalizedRecords],
			@InsertedSubjects AS [InsertedSubjects],
			@InsertedIdentifiers AS [InsertedIdentifiers],
			@InsertedNames AS [InsertedNames],
			CAST(0 AS bit) AS [LockUnavailable];
	END TRY
	BEGIN CATCH
		IF @@TRANCOUNT > 0
			ROLLBACK TRANSACTION;

		THROW;
	END CATCH;
END;
GO
