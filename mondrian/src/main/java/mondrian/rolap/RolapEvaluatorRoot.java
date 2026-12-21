/*
* This software is subject to the terms of the Eclipse Public License v1.0
* Agreement, available at the following URL:
* http://www.eclipse.org/legal/epl-v10.html.
* You must accept the terms of that agreement to use this software.
*
* Copyright (c) 2002-2021 Hitachi Vantara..  All rights reserved.
*/

package mondrian.rolap;

import mondrian.calc.*;
import mondrian.calc.impl.ConstantCalc;
import mondrian.calc.impl.MemberArrayValueCalc;
import mondrian.calc.impl.MemberValueCalc;
import mondrian.calc.impl.TupleValueCalc;
import mondrian.calc.impl.ValueCalc;
import mondrian.olap.*;
import mondrian.olap.fun.CacheFunDef;
import mondrian.server.Execution;
import mondrian.server.Statement;
import mondrian.spi.Dialect;
import mondrian.spi.DialectManager;

import java.util.*;

/**
 * Context at the root of a tree of evaluators.
 *
 * <p>
 * Contains the context that does not change as evaluation context is pushed/popped.
 *
 * @author jhyde
 * @since Nov 11, 2008
 */
class RolapEvaluatorRoot {
  final Map<Object, Object> expResultCache = new HashMap<Object, Object>();
  final Map<Object, Object> tmpExpResultCache = new HashMap<Object, Object>();
  final RolapCube cube;
  final RolapConnection connection;
  final SchemaReader schemaReader;
  final Map<CompiledExpKey, Calc> compiledExps = new HashMap<CompiledExpKey, Calc>();
  final Statement statement;
  final Query query;
  private final Date queryStartTime;
  final Dialect currentDialect;

  int expResultCacheHitCount;
  int expResultCacheMissCount;

  /**
   * Default members of each hierarchy, from the schema reader's perspective. Finding the default member is moderately
   * expensive, but happens very often.
   */
  final RolapMember[] defaultMembers;
  final int[] nonAllPositions;
  int nonAllPositionCount;

  final SolveOrderMode solveOrderMode =
      Util.lookup( SolveOrderMode.class, MondrianProperties.instance().SolveOrderMode.get().toUpperCase(),
          SolveOrderMode.ABSOLUTE );

  final Set<Exp> activeNativeExpansions = new HashSet<Exp>();

  /**
   * The size of the command stack at which we will next check for recursion.
   */
  int recursionCheckCommandCount;
  public final Execution execution;

  /**
   * Creates a RolapEvaluatorRoot.
   *
   * @param statement
   *          statement
   * @deprecated
   */
  public RolapEvaluatorRoot( Statement statement ) {
    this( statement, null );
  }

  public RolapEvaluatorRoot( Execution execution ) {
    this( execution.getMondrianStatement(), execution );
  }

  private RolapEvaluatorRoot( Statement statement, Execution execution ) {
    this( statement, statement.getQuery(), execution );
  }

  // PATCH: Allow a root for a query other than the statement's current query. LookupCube uses it to evaluate
  // expressions in another cube within the source query's execution.
  protected RolapEvaluatorRoot( Statement statement, Query query, Execution execution ) {
    this.execution = execution;
    this.statement = statement;
    this.query = query;
    this.cube = (RolapCube) query.getCube();
    this.connection = statement.getMondrianConnection();
    this.schemaReader = query.getSchemaReader( true );
    this.queryStartTime = new Date();
    List<RolapMember> list = new ArrayList<RolapMember>();
    nonAllPositions = new int[cube.getHierarchies().size()];
    nonAllPositionCount = 0;
    for ( RolapHierarchy hierarchy : cube.getHierarchies() ) {
      RolapMember defaultMember = (RolapMember) schemaReader.getHierarchyDefaultMember( hierarchy );
      assert defaultMember != null;

      if ( ScenarioImpl.isScenario( hierarchy ) && connection.getScenario() != null ) {
        defaultMember = ( (ScenarioImpl) connection.getScenario() ).getMember();
      }

      // This fragment is a concurrency bottleneck, so use a cache of
      // hierarchy usages.
      final HierarchyUsage hierarchyUsage = cube.getFirstUsage( hierarchy );
      if ( hierarchyUsage != null ) {
        if ( defaultMember instanceof RolapMemberBase ) {
          ( (RolapMemberBase) defaultMember ).makeUniqueName( hierarchyUsage );
        }
      }

      list.add( defaultMember );
      if ( !defaultMember.isAll() ) {
        nonAllPositions[nonAllPositionCount] = hierarchy.getOrdinalInCube();
        nonAllPositionCount++;
      }
    }
    this.defaultMembers = list.toArray( new RolapMember[list.size()] );
    this.currentDialect = DialectManager.createDialect( schemaReader.getDataSource(), null );

    this.recursionCheckCommandCount = ( defaultMembers.length << 4 );
  }

  // PATCH: Compiled formulas of calculated members and the cache of their values, see getCalculatedMemberEntry.
  private final boolean calculatedMemberCacheEnabled =
      MondrianProperties.instance().EnableExpCache.get()
          && MondrianProperties.instance().EnableCalculatedMemberCache.get();
  private final Map<RolapCalculatedMember, CalculatedMemberEntry> calculatedMemberEntries =
      new IdentityHashMap<RolapCalculatedMember, CalculatedMemberEntry>();

  /**
   * The compiled formula of a calculated member, and the expression cache descriptor for its values, or null when its
   * values are not cached.
   */
  // PATCH: A new class of the calculated member cache.
  static final class CalculatedMemberEntry {
    final Calc calc;
    final ExpCacheDescriptor cacheDescriptor;
    final CacheReuse cacheReuse;

    private CalculatedMemberEntry( Calc calc, ExpCacheDescriptor cacheDescriptor, CacheReuse cacheReuse ) {
      this.calc = calc;
      this.cacheDescriptor = cacheDescriptor;
      this.cacheReuse = cacheReuse;
    }
  }

  /**
   * Counts the stored values and the cache hits of one cached expression within a query, and stops storing its new
   * values when few of them are reused. A member of a stored list counts as a value, because a long list takes the
   * memory of many values.
   *
   * <p>
   * A query can evaluate a formula for all members of a large hierarchy before it reuses any value, for example in its
   * first column. The check therefore starts only after many stored values. The values which are already stored stay in
   * the cache, so the later evaluations still reuse them. The counts start again when the temporary values of an
   * evaluation pass are removed, see clearResultCache, so each pass can store values.
   */
  // PATCH: A new class of the expression cache reuse check.
  static final class CacheReuse {
    // Fewer hits than a tenth of the stored values save less time than the stored values cost memory.
    private static final int MAX_STORED_VALUES_PER_HIT = 10;

    private final int minStoredValueCount;
    private long storedValueCount;
    private long hitValueCount;
    private boolean storing = true;

    private CacheReuse( int minStoredValueCount ) {
      this.minStoredValueCount = minStoredValueCount;
    }

    boolean isStoring() {
      return storing;
    }

    void countHit( Object value ) {
      hitValueCount += valueCount( value );
    }

    void restart() {
      storedValueCount = 0;
      hitValueCount = 0;
      storing = true;
    }

    void countStored( Object value ) {
      storedValueCount += valueCount( value );
      if ( storedValueCount >= minStoredValueCount && hitValueCount * MAX_STORED_VALUES_PER_HIT < storedValueCount ) {
        storing = false;
      }
    }

    private static int valueCount( Object value ) {
      return value instanceof TupleList ? Math.max( ( (TupleList) value ).size(), 1 ) : 1;
    }
  }

  // PATCH: The minimum stored value count of the reuse check, 0 when there is no check, see CacheReuse.
  private final int reuseCheckMinStoredValueCount =
      MondrianProperties.instance().ExpCacheReuseCheckMinStoredValues.get();
  // PATCH: Identical expressions share the cached results, so they share the reuse counts, see
  // ExpCacheDescriptor.getCacheKey.
  private final Map<Object, CacheReuse> cacheReuses = new HashMap<Object, CacheReuse>();

  /**
   * Returns the reuse counts of an expression whose descriptor checks the reuse of its results, or null when it is not
   * checked.
   *
   * @param cacheDescriptor
   *          Expression cache descriptor
   * @return Reuse counts, or null
   */
  // PATCH: A new method of the expression cache reuse check.
  final CacheReuse getCacheReuse( ExpCacheDescriptor cacheDescriptor ) {
    if ( reuseCheckMinStoredValueCount <= 0 || !cacheDescriptor.isCacheChecked() ) {
      return null;
    }
    final Object cacheKey = cacheDescriptor.getCacheKey();
    CacheReuse cacheReuse = cacheReuses.get( cacheKey );
    if ( cacheReuse == null ) {
      cacheReuse = new CacheReuse( reuseCheckMinStoredValueCount );
      cacheReuses.put( cacheKey, cacheReuse );
    }
    return cacheReuse;
  }


  /**
   * Returns the compiled formula of a calculated member and the cache descriptor of its values. One identity map
   * lookup replaces the lookup of the compiled formula by its expression and the lookup of its cache descriptor.
   *
   * <p>
   * The values are cached when the formula does not depend on the current member of a hierarchy other than the
   * hierarchy of the calculated member. Then the value of the formula is reused for all current members of such
   * hierarchies. The calculated member sets the context of its own hierarchy before its formula is evaluated, so that
   * hierarchy is not counted.
   *
   * @param calculatedMember
   *          Calculated member
   * @param evaluator
   *          Evaluator
   * @return Compiled formula and cache descriptor
   */
  // PATCH: A new method of the calculated member cache.
  final CalculatedMemberEntry getCalculatedMemberEntry( RolapCalculatedMember calculatedMember,
      RolapEvaluator evaluator ) {
    CalculatedMemberEntry entry = calculatedMemberEntries.get( calculatedMember );
    if ( entry == null ) {
      final Calc calc = calculatedMember.getCompiledExpression( this );
      final ExpCacheDescriptor cacheDescriptor =
          isCalculatedMemberCacheUsable() ? createCalculatedMemberCacheDescriptor( calculatedMember, calc, evaluator ) : null;
      final CacheReuse cacheReuse =
          cacheDescriptor != null && reuseCheckMinStoredValueCount > 0 ? new CacheReuse( reuseCheckMinStoredValueCount ) : null;
      entry = new CalculatedMemberEntry( calc, cacheDescriptor, cacheReuse );
      calculatedMemberEntries.put( calculatedMember, entry );
    }
    return entry;
  }

  // PATCH: A new method of the calculated member cache.
  private boolean isCalculatedMemberCacheUsable() {
    return calculatedMemberCacheEnabled && !isNamedSetPositionUsed();
  }

  // PATCH: A formula can read the position of a named set through the current member of a hierarchy or through
  // StrToMember, which the check of each formula does not follow. A query whose formulas, named sets or cube
  // calculated members use the position of a named set does not use the calculated member cache and the caches of
  // the descriptors which are checked, see ExpCacheDescriptor.isCacheChecked.
  private Boolean namedSetPositionUsed;

  // PATCH: A new method of the calculated member cache and the expression cache checks.
  final boolean isNamedSetPositionUsed() {
    if ( namedSetPositionUsed == null ) {
      namedSetPositionUsed = usesNamedSetPosition();
    }
    return namedSetPositionUsed;
  }

  // PATCH: A new method of the calculated member cache.
  private boolean usesNamedSetPosition() {
    final List<Exp> exps = new ArrayList<Exp>();
    for ( Formula formula : query.getFormulas() ) {
      exps.add( formula.getExpression() );
      if ( formula.isMember() ) {
        addFormatExp( exps, formula.getMdxMember() );
      }
    }
    // An axis can read the position of a named set, for example in Generate, while a cached result skips the side
    // effects of an expression on the position, such as Item of the named set.
    for ( QueryAxis axis : query.getAxes() ) {
      exps.add( axis.getSet() );
    }
    if ( query.getSlicerAxis() != null ) {
      exps.add( query.getSlicerAxis().getSet() );
    }
    final NamedSet[] cubeNamedSets = cube.getNamedSets();
    for ( NamedSet namedSet : cubeNamedSets ) {
      exps.add( namedSet.getExp() );
    }
    // The schema resolves the formula of a cube calculated member without the query, so the formula can read only the
    // position of a cube or a schema named set. A cube can have many calculated members, and every query runs this
    // check.
    if ( cubeNamedSets.length > 0 || cube.getSchema().hasNamedSets() ) {
      for ( Member member : cube.getSchemaReader( connection.getRole() ).getCalculatedMembers() ) {
        if ( member.getExpression() != null ) {
          exps.add( member.getExpression() );
        }
        addFormatExp( exps, member );
      }
    }
    return CacheFunDef.usesNamedSetPosition( exps );
  }

  // PATCH: The format expression of a calculated member is evaluated in the context of the cell, so it can read the
  // position of a named set as the formula does.
  private static void addFormatExp( List<Exp> exps, Member member ) {
    final Object formatExp = member.getPropertyValue( Property.FORMAT_EXP_PARSED.name );
    if ( formatExp instanceof Exp ) {
      exps.add( (Exp) formatExp );
    }
  }

  // PATCH: A new method of the calculated member cache.
  private ExpCacheDescriptor createCalculatedMemberCacheDescriptor( RolapCalculatedMember calculatedMember, Calc calc,
      RolapEvaluator evaluator ) {
    // A cache key has no position of a named set, see CacheFunDef.usesNamedSetPositionOrSetAlias.
    if ( isValueCalc( calc ) || CacheFunDef.usesNamedSetPositionOrSetAlias( calculatedMember.getExpression() ) ) {
      return null;
    }
    // The descriptor has its own key: a function such as Rank keys its own cached results by the expression, which is
    // the whole formula when the formula is only a call of that function.
    final ExpCacheDescriptor descriptor =
        new ExpCacheDescriptor( calculatedMember.getExpression(), calc, evaluator, new Object() );
    final int calculationHierarchyOrdinal = calculatedMember.getHierarchyOrdinal();
    int dependentHierarchyCount = 0;
    for ( int hierarchyOrdinal : descriptor.getDependentHierarchyOrdinals() ) {
      if ( hierarchyOrdinal != calculationHierarchyOrdinal ) {
        dependentHierarchyCount++;
      }
    }
    if ( dependentHierarchyCount < defaultMembers.length - 1 ) {
      return descriptor;
    }
    return null;
  }

  // The cache key has the current member of each dependent hierarchy, so it costs more than a cell value lookup or a
  // constant. A cached cell value is also reused only in the cells of the hierarchies which its tuple sets.
  // PATCH: A new method of the calculated member cache.
  private static boolean isValueCalc( Calc calc ) {
    return calc.isWrapperFor( MemberValueCalc.class ) || calc.isWrapperFor( MemberArrayValueCalc.class )
        || calc.isWrapperFor( TupleValueCalc.class ) || calc.isWrapperFor( ValueCalc.class )
        || calc.isWrapperFor( ConstantCalc.class );
  }

  /**
   * Implements a cheap-and-cheerful mapping from expressions to compiled expressions.
   *
   * <p>
   * TODO: Save compiled expressions somewhere better.
   *
   * @param exp
   *          Expression
   * @param scalar
   *          Whether expression is scalar
   * @param resultStyle
   *          Preferred result style; if null, use query's default result style; ignored if expression is scalar
   * @return compiled expression
   */
  final Calc getCompiled( Exp exp, boolean scalar, ResultStyle resultStyle ) {
    CompiledExpKey key = new CompiledExpKey( exp, scalar, resultStyle );
    Calc calc = compiledExps.get( key );
    if ( calc == null ) {
      calc = statement.getQuery().compileExpression( exp, scalar, resultStyle );
      compiledExps.put( key, calc );
    }
    return calc;
  }

  /**
   * Just a simple key of Exp/scalar/resultStyle, used for keeping compiled expressions. Previous to the introduction of
   * this class, the key was a list constructed as Arrays.asList(exp, scalar, resultStyle) and having poorer performance
   * on equals, hashCode, and construction.
   */
  private static class CompiledExpKey {
    private final Exp exp;
    private final boolean scalar;
    private final ResultStyle resultStyle;
    private int hashCode = Integer.MIN_VALUE;

    private CompiledExpKey( Exp exp, boolean scalar, ResultStyle resultStyle ) {
      this.exp = exp;
      this.scalar = scalar;
      this.resultStyle = resultStyle;
    }

    public boolean equals( Object other ) {
      if ( this == other ) {
        return true;
      }
      if ( !( other instanceof CompiledExpKey ) ) {
        return false;
      }
      CompiledExpKey otherKey = (CompiledExpKey) other;
      return this.scalar == otherKey.scalar && this.resultStyle == otherKey.resultStyle && this.exp.equals(
          otherKey.exp );
    }

    public int hashCode() {
      if ( hashCode != Integer.MIN_VALUE ) {
        return hashCode;
      } else {
        int hash = 0;
        hash = Util.hash( hash, scalar );
        hash = Util.hash( hash, resultStyle );
        this.hashCode = Util.hash( hash, exp );
      }
      return this.hashCode;
    }
  }

  /**
   * Evaluates a named set.
   *
   * <p>
   * The default implementation throws {@link UnsupportedOperationException}.
   *
   * @param namedSet
   *          Named set
   * @param create
   *          Whether to create named set evaluator if not found
   */
  protected Evaluator.NamedSetEvaluator evaluateNamedSet( NamedSet namedSet, boolean create ) {
    throw new UnsupportedOperationException();
  }

  /**
   * Evaluates a named set represented by an expression.
   *
   * <p>
   * The default implementation throws {@link UnsupportedOperationException}.
   *
   * @param exp
   *          Expression
   * @param create
   *          Whether to create named set evaluator if not found
   */
  protected Evaluator.SetEvaluator evaluateSet( Exp exp, boolean create ) {
    throw new UnsupportedOperationException();
  }

  /**
   * Returns the value of a parameter, evaluating its default expression if necessary.
   *
   * <p>
   * The default implementation throws {@link UnsupportedOperationException}.
   */
  public Object getParameterValue( ParameterSlot slot ) {
    throw new UnsupportedOperationException();
  }

  /**
   * Puts result in cache.
   *
   * @param key
   *          key
   * @param result
   *          value to be cached
   * @param isValidResult
   *          indicate if this result is valid
   */
  public final void putCacheResult( Object key, Object result, boolean isValidResult ) {
    if ( isValidResult ) {
      expResultCache.put( key, result );
    } else {
      tmpExpResultCache.put( key, result );
    }
  }

  // PATCH: A new method of the expression cache reuse check.
  private void restartCacheReuses() {
    for ( CacheReuse cacheReuse : cacheReuses.values() ) {
      cacheReuse.restart();
    }
    for ( CalculatedMemberEntry entry : calculatedMemberEntries.values() ) {
      if ( entry.cacheReuse != null ) {
        entry.cacheReuse.restart();
      }
    }
  }

  /**
   * Gets result from cache.
   *
   * @param key
   *          cache key
   * @return cached expression
   */
  public final Object getCacheResult( Object key ) {
    Object result = expResultCache.get( key );
    if ( result == null ) {
      // PATCH: The temporary results exist only during a dirty pass, skip the lookup when there are none.
      if ( !tmpExpResultCache.isEmpty() ) {
        result = tmpExpResultCache.get( key );
      }
      expResultCacheMissCount++;
    } else {
      expResultCacheHitCount++; // Only count valid results
    }
    return result;
  }

  /**
   * Clears the expression result cache.
   *
   * @param clearValidResult
   *          whether to clear valid expression results
   */
  public final void clearResultCache( boolean clearValidResult ) {
    if ( clearValidResult ) {
      expResultCache.clear();
    } else {
      // PATCH: The temporary values of a pass are removed, so the reuse counts start again, see CacheReuse.
      restartCacheReuses();
    }
    tmpExpResultCache.clear();
    // PATCH: Lookup cube roots cache results that depend on the same cell reader, so they are cleared together.
    if ( lookupCubeContexts != null ) {
      for ( LookupCubeContext context : lookupCubeContexts.values() ) {
        context.clearResultCache( clearValidResult );
      }
    }
  }

  // PATCH: LookupCube support.
  private Map<String, LookupCubeContext> lookupCubeContexts;
  private int lookupCubeDepth;

  /**
   * Returns the root that owns the lookup cube contexts of the current execution. Contexts are shared by all roots of
   * one execution, so that nested lookups do not create contexts that are never cleared.
   */
  RolapEvaluatorRoot getLookupCubeOwner() {
    return this;
  }

  /**
   * Returns the lookup context for a cube, creating it on first use.
   *
   * @param cubeName
   *          Name of the target cube
   * @return Lookup context
   */
  final LookupCubeContext getLookupCubeContext( String cubeName ) {
    final RolapEvaluatorRoot owner = getLookupCubeOwner();
    if ( owner != this ) {
      return owner.getLookupCubeContext( cubeName );
    }
    if ( lookupCubeContexts == null ) {
      lookupCubeContexts = new HashMap<String, LookupCubeContext>();
    }
    LookupCubeContext context = lookupCubeContexts.get( cubeName );
    if ( context == null ) {
      final RolapCube targetCube = LookupCubeContext.findCube( schemaReader, cubeName );
      context = new LookupCubeContext( this, targetCube );
      lookupCubeContexts.put( cubeName, context );
    }
    return context;
  }

  final int enterLookupCube() {
    final RolapEvaluatorRoot owner = getLookupCubeOwner();
    return ++owner.lookupCubeDepth;
  }

  final void exitLookupCube() {
    getLookupCubeOwner().lookupCubeDepth--;
  }

  /**
   * Get query start time.
   *
   * @return the query start time
   */
  public Date getQueryStartTime() {
    return queryStartTime;
  }
}

// End RolapEvaluatorRoot.java
