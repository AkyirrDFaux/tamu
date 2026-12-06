#pragma once

#include <cstddef>
#include "Core/Types/Enums.h"

// Vector/Matrix support is compiled out on SCALAR_ONLY targets (DAS).
#ifndef SCALAR_ONLY
// A matrix IS its cells: Rows * Cols Numbers and no header. The shape lives in the value's TYPE
// (ValueTypeCode::Matrix in Core/Types/Enums.h), so a 2x3 field is 24 bytes on the wire and in the
// register - not the 28 the old 4-byte height/width prefix cost, which shifted every field behind
// it (owner, 2026-12-06). sizeof(Matrix<2, 3>) == 24 is pinned in test/native/value_shape_test.cpp.
template <size_t Rows, size_t Cols>
class Matrix
{
public:
    Number Data[Rows * Cols];

    // The field type code this matrix's shape is stored under.
    static constexpr uint16_t TypeCode() { return ValueTypeCode::Matrix((uint16_t)Rows, (uint16_t)Cols); }
    // The shape a field of this type must declare in its Size.
    static constexpr uint16_t ByteSize() { return (uint16_t)(Rows * Cols * 4); }

    // Zero-initilialises every element.
    Matrix()
    {
        for (size_t i = 0; i < Rows * Cols; ++i)
        {
            Data[i] = Number(0);
        }
    }

    // Source of truth accessors
    static constexpr uint16_t RowCount() { return static_cast<uint16_t>(Rows); }
    static constexpr uint16_t ColCount() { return static_cast<uint16_t>(Cols); }

    inline Number &operator()(uint16_t Row, uint16_t Col)
    {
        return Data[Row * Cols + Col];
    }

    inline const Number &operator()(uint16_t Row, uint16_t Col) const
    {
        return Data[Row * Cols + Col];
    }

    // Matrix-Vector Multiplication: Result = This * Vec (columns must match vector size)
    template <size_t Size>
    Vector<Rows> operator*(const Vector<Size> &Vec) const
    {
        static_assert(Size == Cols, "Matrix columns must match Vector size");

        Vector<Rows> Result;
        for (uint16_t Row = 0; Row < Rows; ++Row)
        {
            Number RowSum = 0;
            for (uint16_t Col = 0; Col < Cols; ++Col)
            {
                // Accessing row-major data
                RowSum = RowSum + ((*this)(Row, Col) * Vec.Data[Col]);
            }
            Result.Data[Row] = RowSum;
        }
        return Result;
    }

    // Matrix-Matrix Multiplication: Result = This * Other
    // Result dimensions will be [Rows x OtherCols]
    template <size_t OtherCols>
    Matrix<Rows, OtherCols> Multiply(const Matrix<Cols, OtherCols> &Other) const
    {
        Matrix<Rows, OtherCols> Result;

        for (uint16_t i = 0; i < RowCount(); ++i)
        {
            for (uint16_t j = 0; j < Other.ColCount(); ++j)
            {
                Number Sum = 0;
                for (uint16_t k = 0; k < ColCount(); ++k)
                {
                    Sum = Sum + ((*this)(i, k) * Other(k, j));
                }
                Result(i, j) = Sum;
            }
        }
        return Result;
    }

    // Builds a 3x3 homogeneous transformation matrix from a rotation angle, translation and scale
    static Matrix<3, 3> CreateTransform2D(Number Angle, const Vector<2> &Translation, const Vector<2> &Scale = {N(1.0), N(1.0)})
    {
        Matrix<3, 3> Mat = Matrix<3, 3>::Identity();

        Number CosA = cos(Angle);
        Number SinA = sin(Angle);

        // 1. Calculate Rotation/Scale components
        Number R00 = CosA * Scale[0];
        Number R01 = (-SinA) * Scale[1];
        Number R10 = SinA * Scale[0];
        Number R11 = CosA * Scale[1];

        Mat(0, 0) = R00;
        Mat(0, 1) = R01;
        Mat(1, 0) = R10;
        Mat(1, 1) = R11;

        // 2. Compensation: Pre-rotate the translation
        // In the (Local * Base) order, the Local rotation/scale is applied to
        // the translation column. To keep the translation constant, we
        // transform the desired translation vector by the rotation/scale matrix.

        Mat(0, 2) = (R00 * Translation[0]) + (R01 * Translation[1]);
        Mat(1, 2) = (R10 * Translation[0]) + (R11 * Translation[1]);

        return Mat;
    }

    // Static factory for Identity Matrix
    static Matrix<Rows, Cols> Identity()
    {
        static_assert(Rows == Cols, "Identity matrix must be square.");

        Matrix<Rows, Cols> Mat; // Constructor already zero-initialises the buffer

        for (size_t i = 0; i < Rows; ++i)
        {
            Mat(i, i) = Number(1);
        }

        return Mat;
    }
};

// Free-standing Matrix-Matrix Multiplication operator: Result = Lhs * Rhs
template <size_t R1, size_t C1, size_t C2>
Matrix<R1, C2> operator*(const Matrix<R1, C1> &Lhs, const Matrix<C1, C2> &Rhs)
{
    return Lhs.Multiply(Rhs);
}

#endif // SCALAR_ONLY
