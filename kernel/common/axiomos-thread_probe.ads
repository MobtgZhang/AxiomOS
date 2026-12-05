with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Thread_Probe with Pure is
   use type U64;
   Stack_Region : constant U64 := 16#800000#;
   Stack_Pages : constant := 4;
   Stack_Stride : constant U64 := (Stack_Pages + 1) * Page_Size;
   Results_Page : constant U64 := 16#900000#;
   Max_Threads : constant := 8;
   Slots_First : constant := 2;
   Edit_Slot : constant := Slots_First + Max_Threads + 3;
   Test_Mapping : constant U64 := 16#10_0000_0000#;
   Expected : constant U64 := 16#850D_9A0F_29FF_FF87#;
end AxiomOS.Thread_Probe;
