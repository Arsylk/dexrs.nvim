package fixtures;

public class Invokes {
    public static Object[] boxing(int i, long l, double d, boolean z, char c) {
        Integer num = i;
        Long obj = l;
        Double obj2 = d;
        Boolean bool = z;
        Character ch = c;
        return new Object[]{num, obj, obj2, bool, ch};
    }

    public static long callInterfaceRange(Greeter g) {
        return g.wideGreet(1, 2L, 3.0d, 4, 5L, 6.0d);
    }

    public static long callStaticRange() {
        return staticRange(1, 2L, 3.0d, 4, 5.0f, "six");
    }

    public static long callVirtualRange(Base b) {
        return b.wide(1, 2L, 3.0d, 4, 5L, 6.0d);
    }

    public static Object chain(String s) {
        return new StringBuilder(s).append(1).append('c').append(2L).append(3.0d).toString();
    }

    public static boolean equalsCall(Object a, Object b) {
        return a.equals(b);
    }

    static int helper(int x) {
        return x * 2;
    }

    public static Ctor6 newCtor6() {
        return new Ctor6(1, 2L, 3.0d, 4, 5L, 6.0d);
    }

    public static int staticExternal(String s) {
        return Integer.parseInt(s) + Math.abs(-1);
    }

    public static long staticRange(int a, long b, double c, int d, float e, Object f) {
        return (long) a + b + (long) c + (long) d + (long) e + (long) (f != null ? 1 : 0);
    }

    public static int unboxing(Integer i, Long l) {
        return i + (int) l.longValue();
    }

    public static String viaDefault(Greeter g) {
        return g.hello();
    }

    public static String viaInterface(Greeter g) {
        return g.greet("x");
    }

    public static int viaObject(Object o) {
        return o.hashCode() + o.toString().length();
    }

    public static int viaStatic(int x) {
        return helper(x);
    }

    public static int viaVirtual(Base b) {
        return b.value();
    }

    public static class Base {
        protected Base() {
        }

        public String name() {
            return "base";
        }

        public int value() {
            return 1;
        }

        public long wide(int a, long b, double c, int d, long e, double f) {
            return (long) a + b + (long) c + (long) d + e + (long) f;
        }
    }

    public static class Child extends Base {
        private int secret() {
            return 42;
        }

        private long secretWide(int a, long b, double c, int d, long e, double f) {
            return (long) a + b + (long) c + (long) d + e + (long) f;
        }

        public int callSecret() {
            return secret();
        }

        public long callSecretWide() {
            return secretWide(1, 2L, 3.0d, 4, 5L, 6.0d);
        }

        public String name() {
            return super.name().concat("/child");
        }

        public int value() {
            return super.value() + 1;
        }

        public long wide(int a, long b, double c, int d, long e, double f) {
            return super.wide(a, b, c, d, e, f) * 2L;
        }
    }

    public static class Ctor6 {
        final long sum;

        public Ctor6(int a, long b, double c, int d, long e, double f) {
            this.sum = (long) a + b + (long) c + (long) d + e + (long) f;
        }
    }

    public interface Greeter {
        String greet(String who);

        String hello();

        long wideGreet(int a, long b, double c, int d, long e, double f);
    }

    public static class HelloGreeter implements Greeter {
        public String greet(String who) {
            return "hi ".concat(who);
        }

        /* synthetic */
        public String hello() {
            return C9.$default$hello(this);
        }

        public long wideGreet(int a, long b, double c, int d, long e, double f) {
            return (long) a - b;
        }
    }

    /* synthetic class of the unit, printed as a member */
    /* renamed from: fixtures.Invokes$Greeter$-CC */
    /* synthetic */
    public static final class C9 {
        public static String $default$hello(Greeter _this) {
            return _this.greet("default");
        }

        public static Greeter none() {
            return null;
        }
    }
}
