package fixtures.shapes;

public abstract class BaseShape implements Shape {
    protected final String name;

    protected BaseShape(String name) {
        this.name = name;
    }

    public abstract double area();

    public String describe() {
        return this.name;
    }

    public double scaled(double k) {
        return area() * k;
    }
}
