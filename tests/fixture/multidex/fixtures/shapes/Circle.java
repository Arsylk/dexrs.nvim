package fixtures.shapes;

public class Circle extends BaseShape {
    private final double r;

    public Circle(double r) {
        super("circle");
        this.r = r;
    }

    public double area() {
        return this.r * 3.141592653589793d * this.r;
    }
}
