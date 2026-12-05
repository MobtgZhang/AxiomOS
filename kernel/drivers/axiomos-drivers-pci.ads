with AxiomOS.Boot.Protocol;
package AxiomOS.Drivers.PCI is
   generic
      with procedure Visit (Config : U64; Vendor, Product : U16; Result : out Status);
   procedure Enumerate (Info : Boot.Protocol.Boot_Info; Result : out Status);
   procedure Virtio_Resources (Config : U64; Common, Notify, Device_Config, ISR : out U64;
                                Multiplier : out U32; Notify_Size : out U64;
                                Result : out Status; Min_Device_Config : U64 := 0);
   procedure Find_MSIX (Config : U64; Capability, Table : out U64; Result : out Status);
end AxiomOS.Drivers.PCI;
