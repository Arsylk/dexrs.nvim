package fixtures.annot;

import java.lang.annotation.ElementType;
import java.lang.annotation.Retention;
import java.lang.annotation.RetentionPolicy;
import java.lang.annotation.Target;

@Retention(RetentionPolicy.RUNTIME)
@Target({ElementType.TYPE, ElementType.FIELD, ElementType.METHOD, ElementType.PARAMETER, ElementType.CONSTRUCTOR})
public @interface Marker {
    byte b() default (byte) 0x01;

    long big() default 1099511627776L;

    char ch() default 'c';

    boolean flag() default false;

    int id() default 0;

    Inner inner() default @Inner(x = 1);

    int[] ints() default {1, 2, 3};

    Level level() default Level.LOW;

    Level[] levels() default {Level.LOW, Level.HIGH};

    String name() default "unnamed";

    double ratio() default 0.5d;

    float ratioF() default 0.25f;

    short s() default (short) 2;

    String[] tags() default {};

    Class<?> type() default Object.class;

    Class<?>[] types() default {String.class, int.class};
}
