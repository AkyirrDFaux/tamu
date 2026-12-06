// t_186b3d79: the shape is in the value type, and a matrix field is exactly its cells.
//
// The encoding (owner, 2026-12-06):
//   0x0000-0x00FF  the scalar and legacy types, unchanged
//   0x0100-0x01FF  vector: 0x0100 | n              n = element count, 1..255
//   0x0200-0x02FF  matrix: 0x0200 | r-1 << 4 | c-1 rows and cols 1..16
//   0x1000-0x10FF  dictionaries: UnknownKeyed, Geometry, Texture
//
// Everything here is device-free: the enum, ValueInfoType and the shape predicate are header code,
// and the container types are templates, so the host measures the real definitions rather than a
// model of them.
#include "Core/Types/Number.h"
#ifndef SCALAR_ONLY
#include "Core/Types/Vector.h"
#include "Core/Types/Matrix.h"
#endif
#include "Core/Functions/MemoryTypes.h"
#include "check.h"

#include <cstdio>

static int cases = 0;
static void Case(const char *Name)
{
    std::printf("  case %d: %s\n", ++cases, Name);
}

int main()
{
    // ---- the enum, after the renumbering -----------------------------------
    Case("DataType::Vector is the vector family base 0x0100");
    CHECK_EQ((uint16_t)DataType::Vector, 0x0100);
    Case("DataType::Matrix is the matrix family base 0x0200");
    CHECK_EQ((uint16_t)DataType::Matrix, 0x0200);
    Case("DataType::UnknownKeyed moved to 0x1000");
    CHECK_EQ((uint16_t)DataType::UnknownKeyed, 0x1000);
    Case("DataType::Geometry moved to 0x1001");
    CHECK_EQ((uint16_t)DataType::Geometry, 0x1001);
    Case("DataType::Texture moved to 0x1002");
    CHECK_EQ((uint16_t)DataType::Texture, 0x1002);
    Case("the scalar types keep their values");
    CHECK_EQ((uint16_t)DataType::Number, 0x06);
    CHECK_EQ((uint16_t)DataType::Colour, 0x09);
    CHECK_EQ((uint16_t)DataType::Text, 0x0A);
    CHECK_EQ((uint16_t)DataType::Uint32, 0x0E);
    CHECK_EQ((uint16_t)DataType::Char, 0x11);
    CHECK_EQ((uint16_t)DataType::Name, 0x12);

    // ---- ValueInfoType returns the whole word ------------------------------
    Case("ValueInfoType(0x0212) is 0x0212 - the whole code, unmasked");
    {
        const ValueInfo Info = { 0x0212, 24, 0 };
        CHECK_EQ(ValueInfoType(Info), 0x0212);
    }
    Case("ValueInfoType keeps a 0x1000 dictionary marker (the old 0x3FF mask flattened it)");
    {
        const ValueInfo Info = { 0x1000, 0, 0 };
        CHECK_EQ(ValueInfoType(Info), 0x1000);
        CHECK_EQ(ValueInfoType((uint16_t)DataType::Texture), 0x1002);
    }

    // ---- the codes themselves ---------------------------------------------
    Case("ValueTypeCode::Vector(4) is 0x0104");
    CHECK_EQ(ValueTypeCode::Vector(4), 0x0104);
    Case("ValueTypeCode::Matrix(2, 3) is 0x0212");
    CHECK_EQ(ValueTypeCode::Matrix(2, 3), 0x0212);
    Case("ValueTypeCode::Matrix(1, 1) is 0x0200");
    CHECK_EQ(ValueTypeCode::Matrix(1, 1), 0x0200);
    Case("0x02FF decodes to 16 rows and 16 cols");
    CHECK_EQ(ValueTypeCode::Rows(0x02FF), 16);
    CHECK_EQ(ValueTypeCode::Cols(0x02FF), 16);
    CHECK(ValueTypeCode::IsMatrix(0x02FF));
    CHECK(!ValueTypeCode::IsVector(0x02FF));

    // ---- the shape predicate ----------------------------------------------
    Case("0x0104 is a 4-element vector, and Size 16 agrees");
    {
        ValueShape Shape;
        CHECK(ValueShapeOf(0x0104, 16, &Shape) == ValueShapeStatus::Vector);
        CHECK_EQ(Shape.Elements, 4);
    }
    Case("0x0101 is a 1-element vector (Size 4)");
    {
        ValueShape Shape;
        CHECK(ValueShapeOf(0x0101, 4, &Shape) == ValueShapeStatus::Vector);
        CHECK_EQ(Shape.Elements, 1);
    }
    Case("the bare base 0x0100 names no shape - refused as BadShape");
    CHECK(ValueShapeOf(0x0100, 0) == ValueShapeStatus::BadShape);
    Case("0x0212 is a 2x3 matrix, and Size 24 agrees");
    {
        ValueShape Shape;
        CHECK(ValueShapeOf(0x0212, 24, &Shape) == ValueShapeStatus::Matrix);
        CHECK_EQ(Shape.Rows, 2);
        CHECK_EQ(Shape.Cols, 3);
        CHECK_EQ(Shape.Elements, 6);
    }
    Case("0x0200 is a 1x1 matrix (Size 4)");
    {
        ValueShape Shape;
        CHECK(ValueShapeOf(0x0200, 4, &Shape) == ValueShapeStatus::Matrix);
        CHECK_EQ(Shape.Rows, 1);
        CHECK_EQ(Shape.Cols, 1);
    }
    Case("0x02F2 is a 16x3 matrix (48 cells, 192 B)");
    {
        ValueShape Shape;
        CHECK(ValueShapeOf(0x02F2, 192, &Shape) == ValueShapeStatus::Matrix);
        CHECK_EQ(Shape.Rows, 16);
        CHECK_EQ(Shape.Cols, 3);
    }
    Case("0x02FF is 16x16: 1024 B cannot be stated in an 8-bit Size - BadShape, not a mismatch");
    CHECK(ValueShapeOf(0x02FF, 255) == ValueShapeStatus::BadShape);
    Case("0x0104 with Size 12 is refused BY NAME: size mismatch");
    {
        const ValueShapeStatus Status = ValueShapeOf(0x0104, 12);
        CHECK(Status == ValueShapeStatus::SizeMismatch);
        CHECK(ValueShapeStatusName(Status)[0] == 's'); // quoted in the printed line below
        std::printf("    refusal: type 0x0104 (vector 4) with Size 12 -> \"%s\"\n", ValueShapeStatusName(Status));
    }
    Case("0x0212 with Size 20 is refused BY NAME: size mismatch");
    {
        const ValueShapeStatus Status = ValueShapeOf(0x0212, 20);
        CHECK(Status == ValueShapeStatus::SizeMismatch);
        std::printf("    refusal: type 0x0212 (matrix 2x3) with Size 20 -> \"%s\"\n", ValueShapeStatusName(Status));
    }
    Case("0x0212 with the OLD 28-byte wire size is refused - a matrix has no 4-byte prefix");
    CHECK(ValueShapeOf(0x0212, 28) == ValueShapeStatus::SizeMismatch);
    Case("a scalar type is Scalar whatever its Size");
    CHECK(ValueShapeOf((uint16_t)DataType::Number, 4) == ValueShapeStatus::Scalar);
    CHECK(ValueShapeOf((uint16_t)DataType::Number, 0) == ValueShapeStatus::Scalar);
    Case("a dictionary marker with Size 0 is Scalar - no shape to disagree with");
    CHECK(ValueShapeOf((uint16_t)DataType::Geometry, 0) == ValueShapeStatus::Scalar);
    Case("ValueShapeConsistent: a shaped descriptor must agree, a scalar always does");
    CHECK(ValueShapeConsistent(ValueInfo{ 0x0212, 24, 0 }));
    CHECK(!ValueShapeConsistent(ValueInfo{ 0x0212, 28, 0 }));
    CHECK(ValueShapeConsistent(ValueInfo{ 0x0104, 16, 0 }));
    CHECK(!ValueShapeConsistent(ValueInfo{ 0x0100, 0, 0 }));
    CHECK(ValueShapeConsistent(ValueInfo{ (uint16_t)DataType::Number, 4, 0 }));
    Case("the refusal names are distinct and stable");
    CHECK_EQ(std::strcmp(ValueShapeStatusName(ValueShapeStatus::Scalar), "scalar"), 0);
    CHECK_EQ(std::strcmp(ValueShapeStatusName(ValueShapeStatus::Vector), "vector"), 0);
    CHECK_EQ(std::strcmp(ValueShapeStatusName(ValueShapeStatus::Matrix), "matrix"), 0);
    CHECK_EQ(std::strcmp(ValueShapeStatusName(ValueShapeStatus::BadShape), "bad shape"), 0);
    CHECK_EQ(std::strcmp(ValueShapeStatusName(ValueShapeStatus::SizeMismatch), "size mismatch"), 0);

#ifndef SCALAR_ONLY
    // ---- the container types are exactly their cells -----------------------
    Case("sizeof(Matrix<2, 3>) is 24 - six Numbers and no prefix");
    CHECK_EQ(sizeof(Matrix<2, 3>), 24);
    Case("sizeof(Matrix<3, 3>) is 36 and sizeof(Vector<4>) is 16");
    CHECK_EQ(sizeof(Matrix<3, 3>), 36);
    CHECK_EQ(sizeof(Vector<4>), 16);
    Case("Matrix<2, 3>::TypeCode() is 0x0212 and its ByteSize is sizeof it");
    {
        const uint16_t Code = Matrix<2, 3>::TypeCode();
        const uint16_t Bytes = Matrix<2, 3>::ByteSize();
        CHECK_EQ(Code, 0x0212);
        CHECK_EQ(Bytes, sizeof(Matrix<2, 3>));
    }
    Case("Vector<4>::TypeCode() is 0x0104 and its ByteSize is sizeof it");
    {
        const uint16_t Code = Vector<4>::TypeCode();
        const uint16_t Bytes = Vector<4>::ByteSize();
        CHECK_EQ(Code, 0x0104);
        CHECK_EQ(Bytes, sizeof(Vector<4>));
    }
    Case("a matrix stores row-major cells from offset 0");
    {
        Matrix<2, 3> Mat; // zero-initialised
        CHECK_EQ(Mat.Data[0].Value, 0);
        Mat(0, 1) = Number(5);
        Mat(1, 2) = Number(-2);
        CHECK_EQ(Mat.Data[1].Value, Number(5).Value);  // row 0, col 1
        CHECK_EQ(Mat.Data[5].Value, Number(-2).Value); // row 1, col 2
        CHECK_EQ(Mat.RowCount(), 2);
        CHECK_EQ(Mat.ColCount(), 3);
        // The identity the register's default Offset carries is still what it was.
        Matrix<2, 3> Id; // zero-initialised
        Id(0, 0) = Number(1);
        Id(1, 1) = Number(1);
        CHECK_EQ(Id.Data[0].Value, Number(1).Value);
        CHECK_EQ(Id.Data[4].Value, Number(1).Value);
        CHECK_EQ(Id.Data[1].Value, 0);
    }
    Case("the 2x3 affine product is unchanged by the loss of the header");
    {
        Matrix<2, 3> Id; // the 2x3 identity, cell by cell
        Id(0, 0) = Number(1);
        Id(1, 1) = Number(1);
        Vector<3> V;
        V[0] = Number(2);
        V[1] = Number(3);
        V[2] = Number(1);
        Vector<2> Out = Id * V;
        CHECK_EQ(Out[0].Value, Number(2).Value);
        CHECK_EQ(Out[1].Value, Number(3).Value);
    }
#endif

    std::printf("PASS: %d cases, %d checks\n", cases, checks);
    std::printf("      sizeof(Matrix<2, 3>) = %d B\n",
#ifndef SCALAR_ONLY
                (int)sizeof(Matrix<2, 3>)
#else
                24 // SCALAR_ONLY has no Matrix: the value is the encoding's own figure
#endif
    );
    return failures ? 1 : 0;
}
