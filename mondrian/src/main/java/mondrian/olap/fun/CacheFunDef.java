/*
* This software is subject to the terms of the Eclipse Public License v1.0
* Agreement, available at the following URL:
* http://www.eclipse.org/legal/epl-v10.html.
* You must accept the terms of that agreement to use this software.
*
* Copyright (c) 2002-2017 Hitachi Vantara..  All rights reserved.
*/

package mondrian.olap.fun;

import mondrian.calc.*;
import mondrian.calc.impl.GenericCalc;
import mondrian.calc.impl.GenericIterCalc;
import mondrian.mdx.MdxVisitorImpl;
import mondrian.mdx.MemberExpr;
import mondrian.mdx.NamedSetExpr;
import mondrian.mdx.ResolvedFunCall;
import mondrian.olap.*;
import mondrian.olap.type.SetType;
import mondrian.olap.type.Type;

import java.io.PrintWriter;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * Definition of the <code>Cache</code> system function, which is smart enough
 * to evaluate its argument only once.
 *
 * @author jhyde
 * @since 2005/8/14
 */
public class CacheFunDef extends FunDefBase {
    static final String NAME = "Cache";
    private static final String SIGNATURE = "Cache(<<Exp>>)";
    private static final String DESCRIPTION =
        "Evaluates and returns its sole argument, applying statement-level caching";
    private static final Syntax SYNTAX = Syntax.Function;
    static final CacheFunResolver Resolver = new CacheFunResolver();

    CacheFunDef(
        String name,
        String signature,
        String description,
        Syntax syntax,
        int category,
        Type type)
    {
        super(
            name, signature, description, syntax,
            category, new int[] {category});
        Util.discard(type);
    }

    public void unparse(Exp[] args, PrintWriter pw) {
        args[0].unparse(pw);
    }

    public Calc compileCall(ResolvedFunCall call, ExpCompiler compiler) {
        final Exp exp = call.getArg(0);
        // PATCH: Identical expressions share the results, see cacheKey.
        final ExpCacheDescriptor cacheDescriptor =
                new ExpCacheDescriptor(exp, compiler, cacheKey(exp, compiler));
        if (call.getType() instanceof SetType) {
            return new GenericIterCalc(call) {
                public Object evaluate(Evaluator evaluator) {
                    return evaluator.getCachedResult(cacheDescriptor);
                }

                public Calc[] getCalcs() {
                    return new Calc[] {cacheDescriptor.getCalc()};
                }

                public ResultStyle getResultStyle() {
                    // cached lists are immutable
                    return ResultStyle.LIST;
                }
            };
        } else {
            return new GenericCalc(call) {
                public Object evaluate(Evaluator evaluator) {
                    return evaluator.getCachedResult(cacheDescriptor);
                }

                public Calc[] getCalcs() {
                    return new Calc[] {cacheDescriptor.getCalc()};
                }

                public ResultStyle getResultStyle() {
                    return ResultStyle.VALUE;
                }
            };
        }
    }

    // PATCH: Identical expressions of one cube share the cached results, for
    // example the set of Sum(Filter(...)) / Count(Filter(...)). The MDX text
    // identifies an expression, unless it uses the position of a named set
    // or a set alias, see usesNamedSetPositionOrSetAlias.
    static Object cacheKey(Exp exp, ExpCompiler compiler) {
        if (usesNamedSetPositionOrSetAlias(exp)) {
            return exp;
        }
        return Arrays.asList(
            compiler.getEvaluator().getCube(), Util.unparse(exp));
    }

    /**
     * Returns whether the expression uses the CurrentOrdinal or the Current
     * tuple of a named set. The iteration of a named set sets the current
     * members to its current tuple, which a cache key has, but not its
     * position. Such an expression can have another value in each position,
     * also when a tuple overrides the current members.
     */
    public static boolean usesNamedSetPosition(Exp exp) {
        return usesNamedSetState(exp, false);
    }

    /**
     * Returns whether the expression uses the position of a named set, see
     * usesNamedSetPosition, or a set alias. The MDX text names a set alias
     * ({...} AS name) by its name, and two formulas can define an alias with
     * the same name for other sets.
     */
    public static boolean usesNamedSetPositionOrSetAlias(Exp exp) {
        return usesNamedSetState(exp, true);
    }

    // The function follows the formulas of the calculated members which the
    // expression names. It does not find a calculated member which the
    // expression reaches only through the current member of a hierarchy or
    // through StrToMember.
    private static boolean usesNamedSetState(
        Exp exp,
        final boolean includeSetAliases)
    {
        final boolean[] found = {false};
        final Set<Member> visitedMembers = new HashSet<Member>();
        exp.accept(
            new MdxVisitorImpl() {
                public Object visit(ResolvedFunCall call) {
                    final FunDef funDef = call.getFunDef();
                    if (funDef instanceof NamedSetCurrentOrdinalFunDef
                        || funDef instanceof NamedSetCurrentFunDef)
                    {
                        found[0] = true;
                    }
                    return null;
                }

                public Object visit(NamedSetExpr namedSetExpr) {
                    if (includeSetAliases
                        && namedSetExpr.getNamedSet()
                            instanceof Query.ScopedNamedSet)
                    {
                        found[0] = true;
                    }
                    return null;
                }

                public Object visit(MemberExpr memberExpr) {
                    final Member member = memberExpr.getMember();
                    if (member.isCalculated()
                        && member.getExpression() != null
                        && visitedMembers.add(member))
                    {
                        member.getExpression().accept(this);
                    }
                    return null;
                }
            });
        return found[0];
    }

    public static class CacheFunResolver extends ResolverBase {
        CacheFunResolver() {
            super(NAME, SIGNATURE, DESCRIPTION, SYNTAX);
        }

        public FunDef resolve(
            Exp[] args,
            Validator validator,
            List<Conversion> conversions)
        {
            if (args.length != 1) {
                return null;
            }
            final Exp exp = args[0];
            final int category = exp.getCategory();
            final Type type = exp.getType();
            return new CacheFunDef(
                NAME, SIGNATURE, DESCRIPTION, SYNTAX,
                category, type);
        }

        public boolean requiresExpression(int k) {
            return false;
        }
    }
}

// End CacheFunDef.java
