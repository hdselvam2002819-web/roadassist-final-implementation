import 'package:flutter/material.dart';

// Shared by Driver and Garage so the same request stage always has the
// same accessible, soft-colour status chip. Payment states have their own
// server-owned colours and are intentionally not included here.
typedef RequestProgressStatusColors = (Color, Color, Color);

RequestProgressStatusColors? requestProgressStatusColors(String status) =>
    switch (status.toLowerCase()) {
      'accepted' => (
          const Color(0xFFDCEEFF), // light blue background
          const Color(0xFF0D5EA8), // dark blue text
          const Color(0xFFA9CFF5), // blue border
        ),
      'on_the_way' => (
          const Color(0xFFFFE7C7), // soft orange background
          const Color(0xFF9A5B00), // dark amber text
          const Color(0xFFF2C27D), // orange border
        ),
      'arrived' => (
          const Color(0xFFDDF5EE), // mint/teal background
          const Color(0xFF0F766E), // dark teal text
          const Color(0xFF9BD8CB), // teal border
        ),
      'in_progress' => (
          const Color(0xFFECE4FF), // light purple background
          const Color(0xFF6B46C1), // purple text
          const Color(0xFFC8B5F6), // purple border
        ),
      _ => null,
    };
