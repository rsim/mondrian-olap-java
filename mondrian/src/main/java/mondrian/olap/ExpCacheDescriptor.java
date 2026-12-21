/*
// This software is subject to the terms of the Eclipse Public License v1.0
// Agreement, available at the following URL:
// http://www.eclipse.org/legal/epl-v10.html.
// You must accept the terms of that agreement to use this software.
//
// Copyright (C) 2005-2005 Julian Hyde
// Copyright (C) 2005-2017 Hitachi Vantara
// All Rights Reserved.
*/

package mondrian.olap;

import mondrian.calc.*;
import mondrian.calc.impl.BetterExpCompiler;

import java.util.ArrayList;
import java.util.List;

/**
 * Holds information necessary to add an expression to the expression result
 * cache (see {@link Evaluator#getCachedResult(ExpCacheDescriptor)}).
 *
 * @author jhyde
 * @since Aug 16, 2005
 */
public class ExpCacheDescriptor {
    private final Exp exp;
    private int[] dependentHierarchyOrdinals;
    private final Calc calc;
    // PATCH: Identifies the results of the expression in the cache key, see getCacheKey.
    private final Object cacheKey;
    // PATCH: Whether the evaluator checks the query and the reuse before it caches the results, see isCacheChecked.
    private final boolean cacheChecked;

    /**
     * Creates a descriptor with a given compiled expression.
     *
     * @param exp Expression
     * @param calc Compiled expression
     * @param evaluator Evaluator
     */
    public ExpCacheDescriptor(Exp exp, Calc calc, Evaluator evaluator) {
        // PATCH: The expression identifies its results, see getCacheKey.
        this(exp, calc, evaluator, exp);
    }

    /**
     * Creates a descriptor with a given compiled expression whose results are
     * identified by a given key.
     *
     * @param exp Expression
     * @param calc Compiled expression
     * @param evaluator Evaluator
     * @param cacheKey Key of the results, see {@link #getCacheKey()}
     */
    // PATCH: A constructor with the key of the results.
    public ExpCacheDescriptor(
        Exp exp, Calc calc, Evaluator evaluator, Object cacheKey)
    {
        this(exp, calc, evaluator, cacheKey, false);
    }

    /**
     * Creates a descriptor whose results are identified by a given key, and
     * whose results the evaluator caches only when the query allows it and
     * while they are reused.
     *
     * @param exp Expression
     * @param calc Compiled expression
     * @param evaluator Evaluator
     * @param cacheKey Key of the results, see {@link #getCacheKey()}
     * @param cacheChecked Whether the evaluator checks the query and the
     *   reuse before it caches the results, see {@link #isCacheChecked()}
     */
    // PATCH: A constructor with the key of the results and the cache check.
    public ExpCacheDescriptor(
        Exp exp, Calc calc, Evaluator evaluator, Object cacheKey,
        boolean cacheChecked)
    {
        this.calc = calc;
        this.exp = exp;
        this.cacheKey = cacheKey;
        this.cacheChecked = cacheChecked;
        computeDepends(calc, evaluator);
    }

    /**
     * Creates a descriptor.
     *
     * @param exp Expression
     * @param evaluator Evaluator
     */
    public ExpCacheDescriptor(Exp exp, Evaluator evaluator) {
        this(exp, new BetterExpCompiler(evaluator, null));
    }

    /**
     * Creates a descriptor.
     *
     * @param exp Expression
     * @param compiler Compiler
     */
    public ExpCacheDescriptor(Exp exp, ExpCompiler compiler) {
        // PATCH: The expression identifies its results, see getCacheKey.
        this(exp, compiler, exp);
    }

    /**
     * Creates a descriptor whose results are identified by a given key.
     *
     * @param exp Expression
     * @param compiler Compiler
     * @param cacheKey Key of the results, see {@link #getCacheKey()}
     */
    // PATCH: A constructor with the key of the results.
    public ExpCacheDescriptor(Exp exp, ExpCompiler compiler, Object cacheKey) {
        this.exp = exp;
        this.cacheKey = cacheKey;
        this.cacheChecked = false;

        // Compile expression.
        Calc calc = compiler.compile(exp);
        if (calc == null) {
            // now allow conversions
            calc = compiler.compileAs(exp, null, ResultStyle.ANY_ONLY);
        }
        this.calc = calc;

        // Compute list of dependent dimensions.
        computeDepends(calc, compiler.getEvaluator());
    }

    private void computeDepends(Calc calc, Evaluator evaluator) {
        final List<Integer> ordinalList = new ArrayList<Integer>();
        final Member[] members = evaluator.getMembers();
        for (int i = 0; i < members.length; i++) {
            Hierarchy hierarchy = members[i].getHierarchy();
            if (calc.dependsOn(hierarchy)) {
                ordinalList.add(i);
            }
        }
        dependentHierarchyOrdinals = new int[ordinalList.size()];
        for (int i = 0; i < dependentHierarchyOrdinals.length; i++) {
            dependentHierarchyOrdinals[i] = ordinalList.get(i);
        }
    }

    public Exp getExp() {
        return exp;
    }

    /**
     * Returns the object which identifies the results of the expression in
     * the cache key. Descriptors with equal keys share the cached results.
     */
    // PATCH: The key of the results, see the constructors with a cache key.
    public Object getCacheKey() {
        return cacheKey;
    }

    /**
     * Returns whether the evaluator checks the query and the reuse before it
     * caches the results of the expression. It does not cache them in a query
     * which uses the position of a named set, because a formula can read the
     * position through StrToMember, which the cache key does not have. It
     * stops storing new results within a query when few of its stored results
     * are reused, see the property
     * mondrian.expCache.reuseCheck.minStoredValues.
     */
    // PATCH: A new method of the expression cache checks.
    public boolean isCacheChecked() {
        return cacheChecked;
    }

    public Calc getCalc() {
        return calc;
    }

    public Object evaluate(Evaluator evaluator) {
        return calc.evaluate(evaluator);
    }

    /**
     * Returns the ordinals of the hierarchies which this expression is
     * dependent upon. When the cache descriptor is used to generate a cache
     * key, the key will consist of a member from each of these hierarchies.
     */
    public int[] getDependentHierarchyOrdinals() {
        return dependentHierarchyOrdinals;
    }

}

// End ExpCacheDescriptor.java
