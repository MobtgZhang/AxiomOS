with AxiomOS.HAL.CPU;
with AxiomOS.Memory.Physical;
package AxiomOS.Drivers.DMA is
   type Coherent_Buffer is limited private;
   procedure Allocate_Identity (Pages : in out Memory.Physical.Allocator;
                                Count : Positive; Alignment, Limit : U64;
                                Buffer : in out Coherent_Buffer; Result : out Status);
   procedure Release_After_Stop (Pages : in out Memory.Physical.Allocator;
                                  Buffer : in out Coherent_Buffer; Result : out Status);
   function CPU_Address (Buffer : Coherent_Buffer) return U64;
   function Bus_Address (Buffer : Coherent_Buffer) return U64;
   procedure Sync_For_Device renames HAL.CPU.IO_Fence;
   procedure Sync_For_CPU renames HAL.CPU.IO_Fence;
private
   type Coherent_Buffer is limited record
      Address : U64 := 0;
      Count : Natural := 0;
   end record;
end AxiomOS.Drivers.DMA;
