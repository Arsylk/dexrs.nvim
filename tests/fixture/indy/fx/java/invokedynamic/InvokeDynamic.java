package fx.java.invokedynamic;

import java.io.Serializable;
import java.util.Comparator;
import java.util.function.BiFunction;
import java.util.function.Function;
import java.util.function.IntBinaryOperator;
import java.util.function.IntSupplier;
import java.util.function.IntUnaryOperator;
import java.util.function.Supplier;

public class InvokeDynamic {
    int base = 3;

    public static Function<Integer, long[]> arrayConstructor() {
        return x$0 -> new long[x$0];
    }

    public static IntUnaryOperator block() {
        return x -> {
            int y = x * x;
            if (y <= 100) {
                return y;
            }
            return 100;
        };
    }

    public static IntUnaryOperator capturing(int k) {
        return x -> x + k;
    }

    public static IntUnaryOperator compose(IntUnaryOperator f, IntUnaryOperator g) {
        return x -> g.applyAsInt(f.applyAsInt(x));
    }

    public static Supplier<InvokeDynamic> constructor() {
        return InvokeDynamic::new;
    }

    public static Mapper<String, Integer> generic() {
        return s -> Integer.valueOf(!s.isEmpty() ? s.charAt('\u0000') : '\u0000');
    }

    public static Supplier<String> multiCapture(int a, long b, double c, String d) {
        return () -> d + a + b + c;
    }

    public static IntBinaryOperator nonCapturing() {
        return (a, b) -> a * b + twice(a);
    }

    public static Comparator<String> serializable() {
        return (Comparator<String> & Serializable) ((a, b) -> a.length() - b.length());
    }

    public static BiFunction<Integer, Integer, Integer> staticRef() {
        return Integer::sum;
    }

    static int twice(int x) {
        return x * 2;
    }

    public static Function<String, Integer> unbound() {
        return String::length;
    }

    public static int useAll(InvokeDynamic self) {
        int r = capturing(1).applyAsInt(2);
        r += nonCapturing().applyAsInt(3, 4);
        r += self.bound().getAsInt();
        r += unbound().apply("five");
        r += staticRef().apply(6, 7);
        r += constructor().get().base;
        r += arrayConstructor().apply(2).length;
        r += serializable().compare("a", "bb");
        r += multiCapture(1, 2L, 3.0d, "4").get().length();
        r += compose(capturing(1), block()).applyAsInt(5);
        r += generic().map("x");
        return r;
    }

    public IntSupplier bound() {
        return this::get;
    }

    int get() {
        return this.base;
    }

    public interface Mapper<T, R> {
        R map(T t);
    }
}
