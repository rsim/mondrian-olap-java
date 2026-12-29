# Fork changes vs upstream Mondrian 9.3.0.0

*Catalog of this repository's deltas versus upstream Pentaho Mondrian 9.3.0.0.
The fork exists to serve the mondrian-olap JRuby gem; its changes cluster into
behavioral fixes/extensions, concurrency hardening, Java 17 / JRuby platform
accommodations, and dependency swaps.*

**Maintenance rule:** when you add a new `// PATCH:` to the source, add it to
this catalog in the same change. If this file ever drifts, the source of truth
is the marker scan:

```
grep -rn "PATCH:" mondrian/src/main/java --include="*.java"
```

(~194 hits at the time of writing; a handful more live under `mondrian/src/it/java`.)
A few fork deltas carry no marker because they are whole new files
(`FormatAwareFunDef`) or build-level changes (the poms) — those are covered in
the later sections.

---

## 1. Behavioral changes

### 1.1 Member-lookup API additions

Two methods were added to the schema/member reader stack, primarily for
callers (such as the mondrian-olap gem) that need fast key-based member access
and existence-of-children checks without materializing child lists:

- `SchemaReader#getLevelMemberByUniqueKey(Level, Object)` — find a member of a
  level by its key value.
- `SchemaReader#hasMemberChildren(Member)` — does a member have at least one
  child?

Both are declared on the interfaces and threaded through every implementation
in the decorator stack:

| Layer | Classes touched |
|---|---|
| Schema reader | `SchemaReader`, `DelegatingSchemaReader`, `RolapSchemaReader` |
| Member reader | `MemberReader`, `DelegatingMemberReader`, `CacheMemberReader`, `NoCacheMemberReader` |
| Caching implementation | `SmartMemberReader` |
| SQL fallback | `SqlMemberSource` |

The real implementations live in `SmartMemberReader`: it builds (lazily, on
first call) a per-level `ConcurrentHashMap` of key → member
(`getLevelMemberByUniqueKey`) and a per-level set of parent unique names that
have children (`hasMemberChildren`), both derived from the already-cached
level member lists. `SqlMemberSource` carries naive linear-scan versions that
"typically will not be used".

### 1.2 Member ordering and order keys

A cluster of patches makes sibling ordering by order key work consistently,
including for parent-child hierarchies and NULL/string keys:

- `RolapMemberBase`: when `mondrian.rolap.compareSiblingsByOrderKey` is on,
  the order key defaults to the member key if none was set
  (`assignOrderKeys` flag, applied in `RolapMemberBase#getOrderKey`). String
  order keys are wrapped in the fork-added
  `RolapMemberBase.CaseInsensitiveString` (a `Collator`-based wrapper giving
  case- and accent-insensitive comparison); a null order key is stored as
  `RolapUtil.sqlNullValue` so it is not silently defaulted to the key.
- `Sorter`: new `Sorter#sortSiblingMembers` and
  `Sorter#sortParentChildMembers` sort children fetched by
  `SqlMemberSource#getMemberChildren` when order keys are assigned;
  `Sorter#compareSiblingMembersByOrderKey` explicitly collates NULL order keys
  before all other values *on both sides* and falls through to
  ordinal/member comparison on ties — returning 0 for distinct members broke
  the total order required by `Comparator` and produced
  "Comparison method violates its general contract!".
- `TupleExpMemoComparator` caches the sort-key value of every tuple in a
  `HashMap` for the whole sort. The upstream Guava cache was bounded to 100000
  entries: in a larger tuple sort it evicted values and evaluated them again.
  A sort key that uses `Now()` (e.g. `DateDiffWorkdays(..., Now())`) returned
  a different value on each evaluation, so `Order` failed with
  "Comparison method violates its general contract!". The preliminary
  evaluation phase can sort the whole crossjoin before non-empty filtering,
  so a query with a small result can hit the limit too.
- `SmartMemberReader#getMembersInLevel` hierarchizes level members once,
  before caching (bounded by `hierarchizeMaxLevelMembers`), and
  `FunUtil#levelMembers` skips re-hierarchizing when the hierarchy's reader is
  a `SmartMemberReader` — the cached list is already ordered.
- `RolapMemberBase#keyToString` (MONDRIAN-2703): large numeric keys no longer
  render member names in scientific notation.

### 1.3 SQL generation — virtual cube tuple queries

Upstream's `SqlTupleReader` could emit invalid or wasteful UNION branches when
reading tuples for a virtual cube. The fork changes
`SqlTupleReader#generateSelectForLevels` and its caller so that:

- `SqlConstraintUtils#addContextConstraint` (and the tuple variant) now
  returns a `boolean`, and `SqlContextConstraint` records it in its
  `addedConstraint` field.
- For a sub-cube of a virtual cube where the current context member belongs
  to an ignored unrelated dimension (no constraint could be added), the
  branch's SELECT is skipped entirely (`SqlTupleReader` returns null for that
  branch and the UNION `prependString` is only appended when a SELECT is
  actually produced).
- If *no* SELECT gets generated at all, `SqlTupleReader` falls back to
  `sqlForEmptyTuple`.
- Constraints are applied *before* the level columns are added
  (`SqlTupleReader#generateSelectForLevels`, "apply constraints first so that
  level tables are added last"), with two exceptions:
  - `RolapNativeTopCount.TopCountConstraint`, whose `SUM(...)` select-list
    expression must come after the level columns.
  - `RolapNativeFilter.FilterConstraint` on a dialect with
    `requiresHavingAlias` (such as MySQL), whose HAVING clause refers to the
    alias of a level column, which must exist first.

  The SELECT skip for a sub-cube is part of the early constraint step, so it
  does not apply to these two constraints. They keep the upstream behavior.
- `SqlContextConstraint` adds the cube's default measure to the base-cube
  list when the selected calculated measures contain no stored measure, so a
  base cube can still be chosen.

### 1.4 SQL generation — join order (ClickHouse-motivated)

`RolapStar.Table#addToFrom` adds the parent (fact) table to the FROM clause
*before* the dimension table, and `AbstractQuerySpec#nonDistinctGenerateSql` /
`SqlConstraintUtils#addContextConstraint` add the fact table to FROM first.
Both carry attribution to
`github.com/SergeiSemenkov/mondrian` commit `365ea5eb`; the motivation stated
in the comments is join performance on ClickHouse (whose join planner is
sensitive to table order).

### 1.5 JDBC temporal value normalization

`SqlStatement#normalizeTemporalValue` (new static method, applied to
accessor results) converts driver-specific temporal types to `java.sql`
types so downstream code can rely on temporal values being `java.util.Date`
instances:

- `java.time.LocalDateTime` → `Timestamp` (MONDRIAN-2714; MySQL Connector/J
  8.0.23+ returns `LocalDateTime` for datetime columns),
- `java.time.LocalDate` → `java.sql.Date` (ClickHouse JDBC driver),
- `oracle.sql.TIMESTAMP` / `oracle.sql.DATE` → converted reflectively (they
  are not `java.util.Date` subclasses unless `oracle.jdbc.J2EE13Compliant`
  is set; reflective because the Oracle driver is not a compile-time
  dependency).

### 1.6 Dialect fixes

| Class | Change |
|---|---|
| `JdbcDialectImpl` | MONDRIAN-2702: default type map sends `Types.BIGINT` to `SqlStatement.Type.LONG` instead of `DOUBLE` (no precision loss for 64-bit keys/measures) |
| `OracleDialect`, `PostgreSqlDialect` | `supportsMultiValueInExpr` returns true (both support multi-column/row-expression `IN` predicates), enabling multi-column IN lists instead of OR chains |
| `MicrosoftSqlServerDialect` | MONDRIAN-990: `quoteStringLiteral` prepends `N` to string literals so non-ASCII characters survive |
| `MariaDBDialect` | `deduceSupportsSelectNotInGroupBy` returns false (MariaDB ColumnStore rejects selecting columns absent from GROUP BY) |
| `Dialect`, `ClickHouseDialect` | new default method `Dialect#getUnionDistinctOperator` returns `union`; `ClickHouseDialect` returns `union distinct`, because ClickHouse rejects a plain `UNION` unless `union_default_mode` is set. `SqlTupleReader` uses it to join the member queries of the base cubes of a virtual cube |

`ClickHouseDialect` itself carries no `PATCH:` markers; only the
`getUnionDistinctOperator` override and the ClickHouse-motivated changes
listed elsewhere in this document are fork deltas.

### 1.7 MDX function library (`mondrian.olap.fun`)

- **Min/Max with dates** — `MinMaxFunDef` is substantially rewritten to
  support DateTime expressions in addition to numeric ones. Because
  Mondrian statically types every calculated member as Numeric regardless of
  its runtime return type, date support relies on runtime `instanceof`
  dispatch in `FunUtil` extreme-value helpers, and `MinMaxFunDef#compileCall`
  compiles the value expression as a generic scalar (not a `DoubleCalc`,
  whose `evaluateDouble` would throw "Expected NUMERIC" on a `Date`). The
  statically-DateTime 2-arg form compiles to an `AbstractDateTimeCalc` so
  `compileDateTime` callers (e.g. VBA `DateDiff` via `JavaFunDef`) can cast
  safely.
- **`FormatAwareFunDef`** (new interface, `mondrian.olap`) — lets a function
  control which argument's format string is inferred for a calculated member
  that has no explicit FORMAT_STRING. `Formula` consults it instead of the
  default depth-first walk (which could pick a numeric measure inside a
  Filter condition); `MinMaxFunDef` implements it (use the value expression
  of the 2-arg form), and `UdfResolver`'s `UdfFunDef` adapter forwards it
  when the wrapped UDF implements the interface.
- **`skipJavaFunDefs`** — `BuiltinFunTable#defineFunctions` reads the
  `mondrian.olap.fun.skipJavaFunDefs` system property (comma-separated
  function names) and skips registering those Vba/Excel `JavaFunDef`s, so a
  schema-level `UserDefinedFunction` with the same name can be used without
  an ambiguous-match error. Read via `System.getProperty` directly (not
  `MondrianProperties`) so tests toggling it per-case see the live value.
- **`Vba`** — the VBA date functions (`DateAdd`, `DateDiff`, `DatePart`,
  `Day`, `Month`, `Year`, `Hour`, `Minute`, `Second`, `Weekday`,
  `DateValue`, `TimeValue`, …) accept `Object` instead of `Date` and coerce
  via the package-private `Vba#castToDate`, again because calculated members
  are always statically typed Numeric. Also: MONDRIAN-2730 fix in `Vba#int_`
  (upstream `v < 0 && v > dv` wrongly returned 0 for −1 < x < 0; now
  `v <= 0`), and deprecated `new Double(s)` replaced with `Double.valueOf`.
  `Vba#cDate` tries the fixed `Locale.US` pattern list `CDATE_PATTERNS`
  before the JVM-locale `DateFormat` instances, because the patterns of a
  locale are not the same in every Java version (Java 9 added a comma
  between the date and the time, and CLDR 42 in Java 20 put a narrow
  no-break space before AM and PM), so the same saved MDX expression gave a
  different result, or an error, after a Java upgrade. The locale formats
  stay as a fallback, and they keep the raw string: a Java 20 or later
  pattern holds the narrow no-break space itself.
- **`JavaFunDef`** — argument evaluation treats the MDX null sentinel
  (`nullValue`) like Java null (upstream only checked Java null), and
  coerces `BigDecimal` arguments to `double` when the target method's
  parameter is `double`.
- **`CaseMatchFunDef` / `CaseTestFunDef`** — CASE expressions accept generic
  Value-typed branches: return type falls back to the first branch's type,
  Member/Tuple branch values are compiled as scalars, and BigDecimal/Double
  operands are compared by double value.
- **`CoalesceEmptyFunDef`** — resolves DateTime and generic Value argument
  types in addition to Numeric and String.
- **`BuiltinFunTable` string `+`** — registers a `MultiResolver` for `+`
  with the signatures `iSSS`, `iSSn` and `iSnS` next to the numeric `+`.
  `"a" + "b"` concatenates as in the Microsoft MDX dialect, and `"a" + 1`
  and `1 + "a"` concatenate as in JavaScript, instead of failing with "No
  function matches signature". `TypeUtil#canConvert` converts neither String
  to Numeric nor Numeric to String, so the numeric overload keeps every
  numeric and member operand pair. A member converts to String and to
  Numeric, and `MultiResolver#resolve` returns the first matching signature,
  so a string with a member resolves to `iSSS` and is not ambiguous. A Value
  or Null operand, for example from `CoalesceEmpty`, from `Properties` with
  a non-literal name or `NULL`, converts to Numeric and to String at the
  same cost, so the string overloads resolve only when an operand has the
  String category. Otherwise `<Value> + <Value>` matches both the numeric
  and the string `+` and fails with "More than one function matches
  signature". `CoalesceEmpty` with a string argument has the String
  category, so `CoalesceEmpty(<measure>, "0") + 1` concatenates (`9`
  gives `91`) and `CoalesceEmpty(<measure>, 0) + 1` adds (`9` gives `10`).
  `RolapNativeSql` excludes a String-returning `+` from the numeric `+`
  SQL compiler. `FunCallSqlCompilerBase#match` compares categories bitwise
  and String (9) passes the Numeric (7) check, so a native Filter compiled
  `("1" + "2") = "12"` to `(1 + 2) = 12`.
  The `+` and `||` operators share `compileStringConcatenation`,
  which compiles the operands as scalars (upstream `||` failed with
  "Expected value of type STRING" for a numeric member value), converts a
  number to its plain decimal form without trailing zeros, an integral type
  and a `BigInteger` exactly, a `Float` from its `Float.toString` form, a
  whole number double from its `Double.toString` form as `DefaultFormatter`
  does (its exact binary value gave `12345669999999999306366976` for
  `1.234567e25`) and another double rounded to its 15
  significant digits (the JDBC driver decides the Java type and the scale of a cell value, so
  `String.valueOf` gave `266773.0` on MySQL, `266773.0000` on PostgreSQL,
  `266773` on Oracle and `565238.1299999999` for a double sum). The result
  therefore differs from `Cast(<expr> AS String)` for a decimal with
  trailing zeros: `Cast` gives `8.00`, the concatenation `8`. It converts
  Infinity and NaN to `Infinity` and `NaN` (the `BigDecimal` constructor
  throws for them and fails the whole query),
  throws the exception which `UdfResolver` returns as the value of a failed
  user-defined function (instead of concatenating the exception text), and
  skips a null operand instead of rendering it as "null".
- **`IsEmptyFunDef`** — registers DateTime overloads on both resolvers:
  `fbD` for the `IsEmpty(<expr>)` function form and `QbD` for the
  `<expr> IS EMPTY` postfix operator. `TypeUtil#canConvert` lets
  `Category.DateTime` convert only to `Value` or to a DateTime constant, so
  without them a date-typed expression matched no overload and validation
  failed with "No function matches signature". The signatures are appended,
  and `MultiResolver#resolve` returns on the first match, so they apply only
  when no String, Numeric, Member or Tuple conversion does.
- **`GenerateFunDef`** — treats a second argument that is a measure with a
  string expression as the string form of `Generate` (returning
  `StringType`), not the set form.
- **`UdfResolver`** — MONDRIAN-2661: if a UDF returns a `TupleList`, use it
  directly instead of re-wrapping; arity is taken from the actual argument
  list rather than fixed at construction.
- **`AggregateFunDef`** — when `mondrian.rolap.EnableInMemoryRollup=false`
  and `Aggregate` is called over single-dimension stored members (no
  expression argument), evaluation reuses the distinct-count code path,
  generating one SQL query with IN conditions instead of rolling up in
  memory (`AggregateFunDef#useRollupAggregate` gates this). Motivation:
  large compound slicers over multiple dimensions could otherwise cause
  `OutOfMemoryError`.
- **`MatchesUdf`** — returns false instead of throwing when an argument is
  null, and stringifies a non-String first argument.
- **`CrossJoinFunDef#nonEmptyList`** — skips the null measure, to which an
  invalid measure resolves when `IgnoreInvalidMembersDuringQuery` is true,
  both among the measures of the query and in the expressions of its
  calculated measures (`MeasureVisitor#process`). As the current measure it
  made an `Aggregate` in a partial rollup fail. When only null measures are
  collected, the current measure is evaluated, as in the native cross join.
- **`NonEmptyCrossJoinFunDef`** — wrapped in `QueryTiming` start/end marks
  (see profiling below).

### 1.8 Evaluation guards and fixes

- `RolapAggregationManager#makeCellRequest` returns a null cell request when
  a coordinate is the `#null` member (such a member's level has no level
  reader; upstream NPE'd later).
- `Formula`'s cycle detection tracks `Member` objects instead of
  `MemberExpr` objects (validation may create new `MemberExpr` wrappers
  around the same member, and `MemberExpr` uses identity equality), and
  catches `MondrianException` during dependent-formula validation (e.g.
  multiplication of measures mis-parsed as a set crossjoin) instead of
  failing the whole validation.
- `UnionRoleImpl#getAccessDetails` (MONDRIAN-2641): the
  `CachingHierarchyAccess` wrapper for unions of >5 roles is disabled — the
  cache returned stale access decisions for union roles.
- `Util#lookup` applies the role to the member or level of a property
  reference such as `[Store].[USA].[WA].[VALUE]`. Upstream resolved it with
  the reader without access control, so the `VALUE` property read the cell
  of a denied member or measure, and the property error message showed that
  a denied member exists. A member with partial access is substituted, so its
  value is the partial rollup.
- `Util#intersect` treats any positive `compareTo` result as "greater".
  Upstream tested for `== 1`, but `String#compareTo` returns the character
  difference, so the `ArraySortedSet` path advanced the wrong side and lost
  common values (`{WA}` ∩ `{CA, OR, WA}` was empty). `SegmentBuilder#rollup`
  uses it for the kept columns of segments with different value lists, so
  the rollup came out empty, the cell request stayed unsatisfied, and the
  same rollup was proposed until the query failed with "Query required more
  than 12 iterations".
- `SegmentBuilder#rollup` intersects the value list of a kept column with
  the intersection of all earlier segments. Upstream intersected it with the
  first segment's list, so a later segment added back values that an earlier
  segment does not have. The rolled-up cells of those values missed that
  segment's part, for example CA and OR without Q1, and queries returned
  wrong totals without an error.
- `RolapProperty` marks internal properties as `dependsOnLevelValue`.
- `QueryTiming` guards the ms/invocation average against division by zero.
- Cancellation: `CancellationChecker#checkCancelOrTimeout` checks the
  interval condition *outside* the `synchronized (execution)` block (the
  interval is now cached on `Execution`, exposed via
  `Execution#getCheckCancelOrTimeoutInterval`), avoiding lock traffic on
  every iteration; `RolapNamedSetEvaluator#ensureList` checks cancellation
  inside the named-set materialization loop to break out of effectively
  infinite set evaluations.

### 1.9 Profiling/timing extensions

`QueryTiming#markFullCount(name, duration, count)` (new) records a duration
with an explicit invocation count. `ResolvedFunCall` gained a `timingName`
property; `RolapCalculatedMember#getExpression` stamps the calculated member's
unique name on its top-level function call, and `RolapProfilingEvaluator`
uses it to attribute evaluation time per calculated member (using
`Evaluator#isDirty` / `Evaluator#getMissCount`, with `isDirty` added to the
`Evaluator` interface and implemented in `RolapEvaluator`).
`NonEmptyCrossJoinFunDef` marks its own timing.

### 1.10 `LookupCube` function

`LookupCube(<Cube Name>, <Expression String>[, SHARED_CONTEXT | <Dimension
or Hierarchy>, ...])` evaluates an MDX expression in another cube (see
[packages/olap-fun.md](../packages/olap-fun.md#cross-cube-lookups-lookupcube-fork)).
The new classes are `LookupCubeFunDef`, `LookupCubeContext` and
`LookupCubeEvaluatorRoot`. `LookupCubeEvaluatorRoot#getQueryStartTime`
returns the start time of the source query, so the formulas of both cubes get
the same time from functions which use it, such as the eazyBI `Now()`.
The `// PATCH:` changes to existing classes are:

- **`BuiltinFunTable`** registers the resolver.
- **`RolapEvaluator#evaluateInCube`** is the entry point. It also limits
  nesting to 16 levels, which stops calculated members of two cubes that look
  each other up.
- **`RolapEvaluatorRoot`**:
  - a protected constructor for a query other than the statement's query;
  - the per-execution lookup contexts, owned by the source root;
  - `clearResultCache`, which also clears the lookup roots.
- **`RolapResult`**:
  - `RolapResultEvaluatorRoot` gains a constructor for a lookup root and
    `getSlicerEvaluator()`. `RolapSetEvaluator` and `RolapNamedSetEvaluator`
    use that method instead of `result.slicerEvaluator`, so sets of the
    target cube are evaluated in its own default context through the source
    result's phase loop. `getParameterValue` uses it for parameter default
    values too.
  - `CompoundSlicerRolapMember` is static and exposes `getTupleList()`, so
    mapped compound slicers can be re-created in the target cube.
- **`RolapCubeHierarchy#lookupCubeMember(RolapMember)`** maps a shared
  dimension member between cubes without SQL.
- **`Query#usesLookupCube`** and **`SqlContextConstraint#isValidContext`**
  disable native NON EMPTY constraints for queries that use `LookupCube`.
  `Query#setUsesLookupCube` marks the target query of a lookup whose
  expression calls `LookupCube` in its turn.
  `Query#resolve` resets the cached flag, because formulas or axes can change.
  `isValidContext` also refuses a context with a null member, or with a
  compound slicer placeholder when the evaluator has no slicer tuples, as in
  the target cube of a mapped `LookupCube` context.
- **`CrossJoinFunDef#nonEmptyList`**, the NON EMPTY crossjoin optimizer, also
  checks calculated measures that call `LookupCube` for data, because their
  values do not come from the stored measures of their expressions. It also
  checks the calculated measures that call `LookupCube` and that the query
  selects with a function, such as `[Measures].AllMembers`.
- **`FastBatchingCellReader.Batch#haveSameClosureColumns`** punts for batches
  of another star.
- **`FastBatchingCellReader#removeHeader`** removes a segment header whose
  body is gone from the index of the header's own star, not of the reader
  cube's star. It finds the star by the cube of the header's measure, because
  the stars of cubes with a filtered fact table share the fact table alias.

### 1.11 Cell formatter restrictions

Cell formatters can be specified in MDX queries with the `CELL_FORMATTER` and
`CELL_FORMATTER_SCRIPT` calculated member properties (see
[packages/spi.md](../packages/spi.md#formatter-spis-and-mondrianrolapformat)).
The `// PATCH:` changes are in **`FormatterFactory`**:

- `createCellFormatter` checks the `mondrian.olap.cellFormatter.allowedClasses`
  (comma-separated class names, a trailing `*` matches by prefix) and
  `mondrian.olap.cellFormatter.scriptEnabled` properties before any class is
  loaded or any script is compiled. The new `MondrianResource` exceptions are
  `CellFormatterClassNotAllowed` and `CellFormatterScriptDisabled`.
- `createFormatter` loads a formatter class without initializing it and
  checks that it implements the formatter interface before it calls the
  constructor.

### 1.12 Calculation performance

- **AND and OR short-circuit** — `BuiltinFunTable` evaluates the second
  operand only when the first one does not decide the result. Upstream
  evaluated both operands whenever the evaluator evaluated axes, which
  `RolapResult#executeStripe` sets for every cell. Both operands are still
  evaluated during a dirty pass (`isEvalAxes() && isDirty()`), so that the
  cell requests of the second operand are collected.
- **Cell lookup** — `RolapStar#getCellFromCache` first checks the segment of
  the last found cell, which the thread-local `Bar` keeps in a soft
  reference. `Segment#matchesSimpleRequest` matches a cell request without
  compound predicates without creating an `AggregationKey`.
- **Base cube key column** — `RolapCubeLevel#getBaseStarKeyColumn` keeps the
  column of the last base cube in one immutable holder, so a virtual cube
  does not look it up for each context member. A map keeps the columns of all
  base cubes, because the requests of measures of two base cubes alternate.
  A missing column is looked up again when `Schema.createDimension` has added
  a dimension to the base cube, which replaces the volatile dimensions array
  of `CubeBase`.
- **Property lookup** — `Property#lookup` with a case-sensitive match looks
  up names and synonyms in one map (names take precedence).
  `RolapMemberBase#getName` reads the name from the property map, and
  `RolapCubeMember#getPropertyValue` passes the looked up property to
  `RolapMemberBase`, when the member class is `RolapMemberBase` itself
  (`RolapMemberBase#hasBasePropertyValues`). A subclass can override
  `getPropertyValue`, so its members use the lookup by name.
- **Dependency fixes** — `NamedSet.Current` and `NamedSet.CurrentOrdinal`
  depend on all hierarchies, because their result depends on the iteration
  position of the named set. `Rank` does not cache a set or a sort result
  whose set or key uses the position of a named set, because `Filter` and
  similar functions remove that dependency (see the shared `Cache()` results).
  A position which the set or the key reads through `StrToMember` is not
  detected, so `Rank` caches such a set or sort result, as upstream.
  `ParallelPeriod(<Level>)` depends on all hierarchies when the level's
  hierarchy is not known at compile time (e.g. `Levels("...")`), because it
  then reads the current member of that hierarchy. `PeriodsToDate(<Level>)`
  does the same. `Existing` also depends on the dependencies of its set
  argument. `Rank` with a sort key also depends on its set, which only its
  sort calculation evaluates. `Generate` of strings also depends on its
  separator. `TopCount`, `BottomCount`, `TopPercent`, `TopSum`,
  `Percentile`, `DrilldownLevelTop` and similar functions keep the
  dependencies of their count, percentage, sum or level on the hierarchies
  of the set, because they evaluate it before the iteration.
- **`HierarchyDependentFunction`** (new interface, `mondrian.spi`) — a
  user-defined function implements it to declare the hierarchies that its
  result depends on. `UdfResolver` depends on all hierarchies for any other
  UDF, as upstream did.
- **Calculated member cache** — with
  `mondrian.expCache.calculatedMembers.enable` (default false) and
  `mondrian.expCache.enable`, `RolapEvaluator#evaluateCurrent` caches the
  value of a calculated measure whose formula does not depend on the current
  members of all hierarchies other than Measures
  (`RolapEvaluatorRoot#getCalculatedMemberEntry`). The key is built before the
  calculated member sets its context, so a cache hit does not change the
  context. The cache lives for one query, as the expression cache. A formula
  which is only a cell value or a constant (`MemberValueCalc`,
  `TupleValueCalc` and similar) is not cached, because its cache key costs
  more than the cell lookup. A formula which uses the position of a named set
  (`CurrentOrdinal`, `Current`) or a set alias, also in the formulas of the
  calculated members which it names, is not cached: a tuple in the formula can
  remove the hierarchies which carry that dependency. The cache is not used in
  non-empty mode, where the key has the current members of all hierarchies,
  for example while `TopCount` evaluates its sort expression. A formula can
  also read the position through the current member of a hierarchy or through
  `StrToMember`, which this check does not follow, so a query whose formulas,
  format expressions, axes, slicer, named sets or cube calculated members use
  the position of a named set does not use the cache
  (`RolapEvaluatorRoot#isCalculatedMemberCacheUsable`). An axis can read the
  position while a cached result skips the side effects of an expression on
  the position, such as `Item` of the named set. The check does not read the
  expressions of `LookupCube`, which the target cube compiles separately.
  The schema resolves a cube calculated member without the query, so the
  query check reads the cube calculated members only when the cube or the
  schema has named sets. Only
  a `RolapCalculatedMember` is cached: one identity map holds its compiled
  formula and cache descriptor, which replaces the lookup of the compiled
  formula by `CompiledExpKey`. A visual total can change its expression, so it
  is not in this map.
- **Expression result cache key** — `RolapEvaluator#getExpResultCacheKey`
  returns an `ExpResultCacheKey`, which computes its hash once instead of
  for each map lookup and the put, and `RolapEvaluatorRoot#getCacheResult`
  skips the temporary results map when it is empty. The key compares the
  context members and the members of the aggregation lists by identity,
  because members with the same unique name are
  equal: members with the same name under one parent, a query calculated
  member which redefines a cube calculated member, and a visual total and the
  member which it wraps. A role with a partial rollup creates a new
  `LimitedRollupMember` object on each read of a member, so the key compares
  such a member by the member which it wraps. The key also has the non-empty
  mode: an expression which depends on all hierarchies has the same members
  in both modes, but in non-empty mode `Descendants` can return only the
  non-empty members. With
  `mondrian.rolap.EnableRolapCubeMemberCache=false` the member readers create
  new member objects on each read, so fewer keys match.
- **Shared `Cache()` results** — `CacheFunDef` identifies its expression by
  the cube, the MDX text and the members and named sets which the text names,
  compared by identity (`ExpCacheDescriptor#getCacheKey`). A query calculated
  member can redefine a cube calculated member with the same name, and members
  with the same name under one parent have the same unique name. Identical
  expressions share the cached result, for example the set of
  `Sum(Filter(...)) / Count(Filter(...))`. A caller which reads a cached list
  as a list or with `evaluate`, such as `IIf`, gets a copy, because a function
  such as `Tail` returns its input list unchanged, and `Hierarchize` then
  sorts it in place. A caller which iterates the set with `evaluateIterable`,
  such as `Count`, gets the cached list itself. A shared set is cached as a
  list, because `Count` would otherwise cache a lazy iterable, which `Sum`
  evaluates again for each use. `Sum`,
  `Avg` and `Aggregate` read the set as a list, so they get a copy, which
  costs less than the evaluation of their value for each tuple. The result of
  an expression which names a named set or a set parameter, such as `{[S]}`
  or `Tail([S], 10)`, is not copied: it can be the list of the named set,
  which sets the position of the named set while the caller iterates it, and a
  copy would not. A set parameter can return the list of a named set, for
  example its default value. A set user-defined function which returns the
  list of a named set that its arguments do not name, through
  `Evaluator#getNamedSetEvaluator`, gets a copy without the position
  callback. Such a result keeps its own cache entry, so
  `Hierarchize(Tail(Cache(...)))` can sort it in place only within that entry.
  `Cache()` does not cache an expression with the `CurrentOrdinal` or the
  `Current` tuple of a named set, also in the formula of a calculated member
  which it names. Such an expression has another value in each iteration
  position, which the cache key does not have: `Filter` and similar functions
  remove the hierarchies of their set from the dependencies, also from the
  dependency on all hierarchies which stands for the position. Such a set is
  compiled as a list, as the cached result, so that an aggregate such as
  `Sum` reads it as a list and processes the unrelated dimensions of a
  virtual cube. A formula can also read the position through `StrToMember`,
  which this check does not follow, so in a query which uses the position
  of a named set each expression keeps the expression object as its key, as
  upstream (`RolapEvaluator#getExpResultCacheKey`). An expression
  with a set alias (`{...} AS name`) keeps the expression object as its key,
  because the MDX text names an alias only by its name, and two formulas can
  define an alias with the same name for other sets.
- **Cached `Descendants`** — `DescendantsFunDef` of a member caches its
  result within the query with the same key as `Cache()`, so
  `Filter(Descendants([Issue].CurrentHierarchyMember, [Issue].[Issue]), ...)`
  reads the descendants once for each issue member, not for each cell. Each
  call returns a copy of the cached list, because a function such as `Tail`
  returns its input list unchanged, and `Hierarchize` then sorts it in place.
  The member argument can read the position of a named set through
  `StrToMember`, which the check of the formula does not follow, so a query
  which uses the position of a named set does not use this cache, as the
  calculated member cache (`ExpCacheDescriptor#isCacheChecked`,
  `RolapEvaluatorRoot#isNamedSetPositionUsed`).
- **Expression cache reuse check** — the calculated member cache and the
  cached `Descendants` count their stored values and cache hits within a
  query (`RolapEvaluatorRoot.CacheReuse`, `ExpCacheDescriptor#isCacheChecked`).
  After a calculated measure or a `Descendants` call has stored
  `mondrian.expCache.reuseCheck.minStoredValues` values (default 100000,
  0 turns the check off), and its hits are fewer than a tenth of its stored
  values, the cache stops storing its new values for the rest of the query.
  A formula whose key depends on several large hierarchies can otherwise
  store one value for each evaluation. A member of a list counts as a value.
  Identical `Descendants` calls share their cached lists, so they share
  their counts. The check starts only after many stored values, because a
  query can evaluate a formula for all members of a hierarchy before it
  reuses any value, for example in its first column. The stored values stay
  in the cache. The counts start again when the temporary values of an
  evaluation pass are removed, so a pass which reads loaded cells can store
  values again. An expression without the check, such as `Cache()`, stores
  all results, as upstream.
- **Previous and next member** — `SmartMemberReader.SiblingIterator` reads
  the siblings of the parent member only when the iteration passes the first
  or the last sibling, and finds the member by identity before `equals`.
  `PrevMember` and `NextMember` of a day read the days of its month, not also
  the months, quarters and years.
- **Role trace messages** — `RoleImpl` builds its `LOGGER.trace` messages
  only when trace logging is enabled. `getAccess` is called for each
  evaluation of a `DefaultMember`.

## 2. Concurrency hardening

Changes that replace upstream's coarse synchronization so many connections /
schemas can be served concurrently:

- **`RolapSchemaPool`** — `mapKeyToSchema` / `mapMd5ToSchema` become
  `ConcurrentHashMap`s, and schema creation is guarded by an array of striped
  locks selected by key hash (`RolapSchemaPool#getLock`): two different
  schemas can now load concurrently, while two requests for the same schema
  still serialize. `remove`/`clear` need no global lock anymore.
- **`SegmentCacheManager`** — upstream's single actor thread becomes a thread
  array (`SegmentCacheManager#threads`, sized by the
  `mondrian.rolap.agg.SegmentCacheManager.actorThreads` system property),
  with the constraint that **at most one command per schema is in flight at a
  time**: `Actor#run` tracks in-progress schema keys in a
  `ConcurrentHashMap` (`processingSchemaKeys`) and requeues messages whose
  schema is busy. Supporting changes: a `getSchema()` method on the actor
  `Message`/`Command` types and on `Locus`
  (`Locus#getSchema` reads it from the execution's statement), shutdown
  coordination across threads, and `ConcurrentHashMap` instead of
  `Collections.synchronizedMap` for the manager's bookkeeping maps.
  `SegmentCacheWorker` and `SegmentCacheIndexImpl` are adapted to the thread
  array (index thread-safety checks accept any actor thread;
  `SegmentCacheIndexImpl` uses `ConcurrentHashMap`).
- **`SqlStatement`** — the `querySemaphore` permit is acquired after the
  segment load callback instead of before it. The callback waits for the
  `SegmentCacheManager` actor, and the actor needs a permit for its own
  cardinality SQL, so holding a permit across that wait deadlocked the engine.
  The permit now covers only the query itself, which is what
  `mondrian.query.limit` describes. After the permit wait, `execute` checks for
  cancel and timeout again and only then starts the SQL timer, so a query that
  times out in the permit queue runs no SQL, and the wait is not SQL time.
- **`SegmentLoader`** — `load` closes the statement right after `processData`
  copies the rows, before `setDataToSegments` sends the segments to the actor.
  The actor queue is bounded, and a full queue blocks the sender. A sender that
  still held its query permit deadlocked the engine when every actor thread
  waited for a permit.
- **`SmartMemberReader`** — the two fork-added lookup caches (§1.1) are
  `ConcurrentHashMap`s.
- **`RolapMemberBase`** — the property-map factory produces
  `ConcurrentHashMap`s and the property getters drop `synchronized`; null
  property values are boxed (a `ConcurrentHashMap` cannot store null).
- **`RolapCube#virtualToBaseMap`** — the virtual-level → base-cube-level
  cache is a `ConcurrentHashMap` and `findBaseCubeLevel` reads it with a
  single `get` instead of `containsKey` + `get`. The map is filled lazily by
  concurrent queries on a shared virtual cube; with a plain `HashMap` a read
  during another thread's resize could return null for a cached level, which
  surfaced as a sporadic `NullPointerException` in
  `RolapStar.Column.COMPARATOR` while building a `ListPredicate`.
- **`RolapConnectionPool`** — max active pooled connections is derived from
  `MondrianProperties#SegmentCacheManagerNumberSqlThreads` + 10 instead of a
  hard-coded 50, keeping the pool aligned with the SQL executor size.

## 3. Platform and consumer compatibility

- **Java 17 accessibility** — methods that the mondrian-olap gem calls
  reflectively are made `public` so they work without `--add-opens`:
  `MondrianOlap4jConnection#getMondrianConnection`,
  `RolapLevel#getTableName`, `RolapHierarchy#getMemberReader` (and the
  override in `RolapCubeHierarchy`).
- **JRuby driver registration** — `MondrianOlap4jDriver`'s static initializer
  skips `DriverManager` registration when
  `-Dmondrian.olap4j.registerDriver=false` is set. Registration is not
  needed by the gem and pinned a global reference to the JRuby runtime,
  preventing its garbage collection.
- **Deprecation cleanups** — `new Double(...)` (removal-deprecated since
  Java 9) replaced with `Double.valueOf` in `Vba`.
- **`OutOfMemory` message without the connect string** — the memory-monitor
  listener in `RolapConnection#executeInternal` no longer appends
  `getConnectString()`. The connect string carries the JDBC user and, for a
  consumer that passes the schema inline, the whole `CatalogContent` XML
  (~160 KB in practice); consumers surface `MemoryLimitExceededException`
  messages to end users. The message keeps its
  `OutOfMemory used=<n>, max=<n>` prefix, which callers match on to detect
  the condition.

## 4. Dependency and build changes

Visible in the root `pom.xml` and `mondrian/pom.xml` plus import-level
patches:

| Dependency | Upstream 9.3 | This fork | Where visible in code |
|---|---|---|---|
| Guava | Guava cache/annotations | **Guava removed entirely**; Caffeine 2.9.3 stays a declared dependency but is not used in code | `TupleExpMemoComparator` (Guava cache replaced with an unbounded `HashMap`, which does not wrap exceptions in `UncheckedExecutionException`, so `CellRequestQuantumExceededException` propagates without the unwrap dance), `Sorter` (dropped `@VisibleForTesting`) |
| commons-lang | `commons-lang` 2.x | **`commons-lang3` 3.17.0** | `RolapConnection`, `Recognizer`, `RolapConnectionTest`, `MondrianFoodMartLoader` (import swaps) |
| Maven repositories | Pentaho Nexus | **local `lib-repo/` file repository only**; everything else from Maven Central | root `pom.xml` `<repositories>`; `lib-repo/` holds eigenbase-xom/-properties/-resgen, javacup, olap4j-xmla, olap4j-tck |
| Parent POM | Pentaho parent | standalone `mondrian-olap:mondrian-parent-pom` | root `pom.xml` |
| Log4j 2 | 2.x | pinned 2.17.1 | version property in root `pom.xml` |

Build targets Java 8 bytecode (`maven.compiler.release` 8); the module
artifact is `mondrian-olap-java`.

## 5. Miscellaneous / test infrastructure

- `MondrianFoodMartLoader` (under `src/it/java`) gained ClickHouse support:
  skip unique indexes (unsupported), `TRUNCATE TABLE` instead of
  `DELETE FROM`, and `Nullable(...)` column wrappers (ClickHouse columns are
  non-nullable by default).
- The primary test suite for fork changes is the JRuby/Minitest suite in the
  repo-root `test/` directory (run via `rake test`), which exercises the
  built JAR through the mondrian-olap gem (see `AGENTS.md`). The legacy Java
  tests are kept, but will be migrated over time to Minitest. These migrations
  will delete the tests from the Java suite without PATCH markers.
